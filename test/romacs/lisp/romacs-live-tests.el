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
          ;; Deletion unloads a file for real: it changes the global
          ;; `features' and `load-history'.  Bind them to copies so a test's
          ;; require, load and unload reach only its own bindings, restored
          ;; when it ends: a fixture feature cannot leak into a later test.
          (features (copy-sequence features)) (load-history (copy-sequence load-history))
          (romacs-live-ledger nil) (romacs-live-last-report nil) (romacs-live--running nil)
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
        (let ((report (romacs-live-tests--update fx)))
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

(defvar rlt-dv2-shared)
(defvar rlt-dv3-shared)
(defvar rlt-dv3-option)
(defvar rlt-dv5-alias)
(defvar rlt-dv5-base)

;;;; Deleted files: variable state

(ert-deftest romacs-live-a-deleted-files-new-variable-is-unbound ()
  ;; A variable the deleted live patch introduced has no owner left: GNU's
  ;; unload semantics make it void, and the ledger drops the file.
  (romacs-live-tests--with fx nil
    ;; The build has no such file: the source adds it, so it is staged.
    (romacs-live-tests--edit fx "lisp/rlt-dv1.el"
                             (romacs-live-tests--file "rlt-dv1"
                                 "(defvar rlt-dv1-new 1)"
                                 "(defun rlt-dv1-f () 1)"))
    (let ((report (romacs-live-tests--update fx)))
      (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-dv1.el") :action) 'stage)))
    (require 'rlt-dv1)
    (should (= rlt-dv1-new 1))
    ;; The source drops it: a plain report row would leave the variable.
    (delete-file (expand-file-name "lisp/rlt-dv1.el" (plist-get fx :src)))
    (let ((report (romacs-live-tests--update fx)))
      (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-dv1.el") :action) 'deleted))
      (should (memq 'rlt-dv1-new (plist-get (romacs-live-tests--row report "lisp/rlt-dv1.el") :variables)))
      (should-not (default-boundp 'rlt-dv1-new)))))

(ert-deftest romacs-live-a-deleted-file-keeps-a-build-owned-variable ()
  ;; A live patch that also defines a build-owned variable cannot take it
  ;; away: deleting the patch leaves the build's definition and value.
  (romacs-live-tests--with fx
      `(("lisp/rlt-dv2.el" . ,(romacs-live-tests--file "rlt-dv2"
                                 "(defvar rlt-dv2-shared 10)"
                                 "(defun rlt-dv2-f () 1)"))
        ("lisp/rlt-dv2b.el" . ,(romacs-live-tests--file "rlt-dv2b"
                                  "(require 'rlt-dv2)"
                                  "(defvar rlt-dv2-shared 10)")))
    (require 'rlt-dv2b)
    (should (= rlt-dv2-shared 10))
    ;; A patch file the source adds defines the same variable.
    (romacs-live-tests--edit fx "lisp/rlt-dv2p.el"
                             (romacs-live-tests--file "rlt-dv2p"
                                 "(defvar rlt-dv2-shared 20)"
                                 "(defun rlt-dv2p-f () 2)"))
    (romacs-live-tests--update fx)
    (require 'rlt-dv2p)
    (should (= rlt-dv2-shared 10))
    (delete-file (expand-file-name "lisp/rlt-dv2p.el" (plist-get fx :src)))
    (let ((report (romacs-live-tests--update fx)))
      (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-dv2p.el") :action) 'deleted))
      (should (default-boundp 'rlt-dv2-shared))
      (should (= rlt-dv2-shared 10))
      (should (cdr (assq 'rlt-dv2-shared
                         (plist-get (romacs-live-tests--row report "lisp/rlt-dv2p.el") :preserved)))))))

(ert-deftest romacs-live-a-deleted-file-keeps-user-and-custom-values ()
  ;; A variable the user changed is not restored from a reload snapshot when
  ;; another loaded file still defines it: no silent loss of user state.  An
  ;; option introduced only by the deleted patch follows GNU and is unbound.
  (romacs-live-tests--with fx
      `(("lisp/rlt-dv3.el" . ,(romacs-live-tests--file "rlt-dv3"
                                 "(defvar rlt-dv3-shared 10)"
                                 "(defun rlt-dv3-f () 1)"))
        ("lisp/rlt-dv3b.el" . ,(romacs-live-tests--file "rlt-dv3b"
                                  "(require 'rlt-dv3)"
                                  "(defvar rlt-dv3-shared 10)")))
    (require 'rlt-dv3b)
    (setq rlt-dv3-shared 99)
    ;; The patch the source adds and then drops defines an option of its own
    ;; and redefines the shared variable.
    (romacs-live-tests--edit fx "lisp/rlt-dv3p.el"
                             (romacs-live-tests--file "rlt-dv3p"
                                 "(defcustom rlt-dv3-option 1 \"An option.\" :type 'integer :group 'romacs-live)"
                                 "(defvar rlt-dv3-shared 10)"
                                 "(defun rlt-dv3p-f () 2)"))
    (romacs-live-tests--update fx)
    (require 'rlt-dv3p)
    (setopt rlt-dv3-option 42)
    (should (= rlt-dv3-option 42))
    (delete-file (expand-file-name "lisp/rlt-dv3p.el" (plist-get fx :src)))
    (let ((report (romacs-live-tests--update fx)))
      (should-not (plist-get report :failed))
      ;; The option was introduced by the deleted file: GNU unloads it.
      (should-not (default-boundp 'rlt-dv3-option))
      ;; The shared variable was user-modified and survives, unchanged.
      (should (= rlt-dv3-shared 99)))))

(ert-deftest romacs-live-a-deleted-file-cancels-timers-and-kills-local-values ()
  ;; GNU's symbol unload cancels timers in buffer-local and default values
  ;; and kills every local binding before it makes the variable void.
  (romacs-live-tests--with fx nil
    (romacs-live-tests--edit fx "lisp/rlt-dv4.el"
                             (romacs-live-tests--file "rlt-dv4"
                                 "(defvar rlt-dv4-timer nil)"
                                 "(defun rlt-dv4-f () 1)"))
    (romacs-live-tests--update fx)
    (require 'rlt-dv4)
    (let ((default-timer (run-at-time 3600 nil #'ignore))
          (local-timer (run-at-time 3600 nil #'ignore))
          (buf1 (generate-new-buffer " *rlt-dv4-1*"))
          (buf2 (generate-new-buffer " *rlt-dv4-2*")))
      (unwind-protect
          (progn
            (setq-default rlt-dv4-timer default-timer)
            (with-current-buffer buf1
              (setq-local rlt-dv4-timer local-timer)
              (should (timerp rlt-dv4-timer)))
            (with-current-buffer buf2
              (setq-local rlt-dv4-timer 7)
              (should (= rlt-dv4-timer 7)))
            (delete-file (expand-file-name "lisp/rlt-dv4.el" (plist-get fx :src)))
            (romacs-live-tests--update fx)
            (should-not (timer--triggered default-timer))
            (should-not (timer--triggered local-timer))
            (should-not (default-boundp 'rlt-dv4-timer))
            (should-not (local-variable-p 'rlt-dv4-timer buf1))
            (should-not (local-variable-p 'rlt-dv4-timer buf2)))
        (kill-buffer buf1)
        (kill-buffer buf2)))))

(ert-deftest romacs-live-a-deleted-file-deletes-an-indirect-variable ()
  ;; GNU's symbol unload deletes an indirect variable's alias instead of
  ;; making the alias symbol void.
  (romacs-live-tests--with fx nil
    (romacs-live-tests--edit fx "lisp/rlt-dv5.el"
                             (romacs-live-tests--file "rlt-dv5"
                                 "(defvar rlt-dv5-base 1)"
                                 "(defvar rlt-dv5-alias 1)"
                                 "(defvaralias 'rlt-dv5-alias 'rlt-dv5-base)"
                                 "(defun rlt-dv5-f () 1)"))
    (romacs-live-tests--update fx)
    (require 'rlt-dv5)
    (should (eq (indirect-variable 'rlt-dv5-alias) 'rlt-dv5-base))
    (delete-file (expand-file-name "lisp/rlt-dv5.el" (plist-get fx :src)))
    (romacs-live-tests--update fx)
    (should (eq (indirect-variable 'rlt-dv5-alias) 'rlt-dv5-alias))
    (should-not (default-boundp 'rlt-dv5-alias))))

(ert-deftest romacs-live-a-deleted-file-refuses-when-its-copy-is-unreadable ()
  ;; No load-history entry or no readable live copy: refuse before touching
  ;; any variable, rather than guessing and losing state.
  (romacs-live-tests--with fx nil
    (romacs-live-tests--edit fx "lisp/rlt-dv6.el"
                             (romacs-live-tests--file "rlt-dv6"
                                 "(defvar rlt-dv6-new 1)"
                                 "(defun rlt-dv6-f () 1)"))
    (romacs-live-tests--update fx)
    (require 'rlt-dv6)
    (let* ((entry (car (plist-get romacs-live-ledger :entries)))
           (file (plist-get entry :file)))
      (delete-file file)
      (delete-file (expand-file-name "lisp/rlt-dv6.el" (plist-get fx :src)))
      (let ((report (romacs-live-tests--update fx)))
        (should (plist-get report :failed))
        (should (default-boundp 'rlt-dv6-new))
        (should (= rlt-dv6-new 1))))))

(ert-deftest romacs-live-unload-variable-state-refuses-before-mutating ()
  ;; The helper is atomic with respect to an already-refused unload: no
  ;; timer is cancelled and no binding is killed.
  (romacs-live-tests--with fx nil
    (romacs-live-tests--edit fx "lisp/rlt-dv7.el"
                             (romacs-live-tests--file "rlt-dv7" "(defvar rlt-dv7-new 1)"))
    (romacs-live-tests--update fx)
    (require 'rlt-dv7)
    (setq rlt-dv7-new 7)
    (let ((timer (run-at-time 3600 nil #'ignore))
          (entry (romacs-live--history-entry
                  (gethash "lisp/rlt-dv7.el"
                           (romacs-live--loaded (romacs-live--lisp-roots (plist-get fx :build)))))))
      (setq-default rlt-dv7-new timer)
      (should-not (romacs-live--unload-variable-state
                   entry
                   (romacs-live-forms-read "(defvar rlt-dv7-new 1)")
                   '("earlier refusal")))
      (should (eq (default-value 'rlt-dv7-new) timer))
      (should-not (timer--triggered timer)))))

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

(ert-deftest romacs-live-a-file-loaded-after-the-survey-is-checked ()
  ;; Staged by the plan, loaded before the apply: its layout is checked then.
  (romacs-live-tests--with fx
      `(("lisp/rlt-lt.el" . ,(romacs-live-tests--file "rlt-lt" "(cl-defstruct rlt-lt-rec a)")))
    (romacs-live-tests--edit fx "lisp/rlt-lt.el" (romacs-live-tests--file "rlt-lt" "(cl-defstruct rlt-lt-rec a b)"))
    (let* ((roots (romacs-live--lisp-roots (plist-get (romacs-live-build) :root)))
           (plan (romacs-live-plan (romacs-live-survey (romacs-live--request (list :kind 'worktree :directory (plist-get fx :src))))
                                   (romacs-live--loaded roots))))
      (should (eq (plist-get (car (plist-get plan :records)) :action) 'stage))
      (require 'rlt-lt)
      (let ((report (romacs-live-apply plan)))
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
reader; the report."
  (let ((done nil))
    (cl-letf (((symbol-function 'message) #'ignore))
      (romacs-live-restore-ledger ledger (lambda () (setq done t))))
    (should done)
    romacs-live-last-report))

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
    (should-error (romacs-live-restore-ledger '(:entries nil) (lambda () (setq called t))) :type 'user-error)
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
  ;; Four blobs, three of them unused for ten days: the one a restart's
  ;; image names stays, the ledger's stays, the recent one stays, the
  ;; other goes.
  (let* ((top (file-name-as-directory (make-temp-file "romacs-live-prune-" t)))
         ;; A quote in the store's path: an image prints it escaped.
         (romacs-live-directory (expand-file-name "the \"live\" store/" top))
         (warm-restart-directory (expand-file-name "images/" top))
         (process-environment (cons (concat "XDG_STATE_HOME=" (expand-file-name "state" top)) process-environment))
         (blob (lambda (c) (make-string 40 c)))
         (old (time-subtract nil (days-to-time 10)))
         (romacs-live-ledger (list :entries (list (list :path "lisp/l.el" :new (funcall blob ?d))))))
    (unwind-protect
        (progn
          (dolist (c '(?a ?b ?c ?d))
            (let ((dir (expand-file-name (funcall blob c) romacs-live-directory)))
              (make-directory dir t)
              (write-region "x" nil (expand-file-name "x.el" dir) nil 'silent)
              (unless (eq c ?c) (set-file-times dir old))))
          (make-directory warm-restart-directory t)
          (write-region (format "(:parts ((romacs-live-restore-ledger :entries ((:file %S)))))"
                                (expand-file-name (concat (funcall blob ?b) "/x.el") romacs-live-directory))
                        nil (expand-file-name "pending.image" warm-restart-directory) nil 'silent)
          ;; An image that cannot be read: nothing is known safe to go.
          (make-directory (expand-file-name "unreadable.image" warm-restart-directory))
          (should-not (romacs-live-prune-store))
          (should (file-directory-p (expand-file-name (funcall blob ?a) romacs-live-directory)))
          (delete-directory (expand-file-name "unreadable.image" warm-restart-directory))
          (let ((removed (romacs-live-prune-store)))
            (should (equal (mapcar #'file-name-nondirectory removed) (list (funcall blob ?a))))
            (should (file-directory-p (expand-file-name (funcall blob ?b) romacs-live-directory)))
            (should (file-directory-p (expand-file-name (funcall blob ?c) romacs-live-directory)))
            (should (file-directory-p (expand-file-name (funcall blob ?d) romacs-live-directory)))))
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
    (cl-letf (((symbol-function 'romacs-mcp--instance) #'ignore)
              ((symbol-function 'romacs-mcp-defer) #'ignore)
              ((symbol-function 'romacs-live-start)
               (lambda (source &rest _) (setq captured source))))
      (romacs-live-mcp-update args)
      (should (equal captured '(:kind files :files ("/tmp/repo/lisp/a.el" "/tmp/abs.el")))))))

(ert-deftest romacs-live-a-deleted-provider-without-dependents-returns-to-the-build ()
  ;; The source deletes a file the session loads live: its implementation
  ;; unloads, the build's own copy loads back (the install still has it),
  ;; the live-only residue goes with it, and the ledger entry retires so
  ;; a restart's image carries no removed override.
  (romacs-live-tests--with fx
      `(("lisp/rlt-dd.el" . ,(romacs-live-tests--file "rlt-dd" "(defun rlt-dd-f () 1)")))
    (require 'rlt-dd)
    (romacs-live-tests--edit fx "lisp/rlt-dd.el"
                             (romacs-live-tests--file "rlt-dd" "(defun rlt-dd-f () 2)"
                                                      "(defun rlt-dd-extra () 42)" "(defvar rlt-dd-xvar 42)"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-dd-extra) 42))
    (delete-file (expand-file-name "lisp/rlt-dd.el" (plist-get fx :src)))
    (let ((report (romacs-live-tests--update fx)))
      (should-not (plist-get report :refusals))
      (should-not (plist-get report :failed))
      (let ((row (romacs-live-tests--row report "lisp/rlt-dd.el")))
        (should (eq (plist-get row :action) 'deleted))
        (should (plist-get row :restored)))
      ;; The build's implementation runs again; the live-only residue is
      ;; gone with the file.
      (should (= (funcall 'rlt-dd-f) 1))
      (should-not (fboundp 'rlt-dd-extra))
      (should-not (boundp 'rlt-dd-xvar))
      (should (featurep 'rlt-dd))
      ;; One load-history entry says what the file is now: the build's.
      (should (= 1 (cl-count-if (lambda (e) (and (stringp (car e)) (string-suffix-p "rlt-dd.el" (car e)))) load-history)))
      ;; The ledger is empty: nothing left for a restart's image to put back.
      (should-not romacs-live-ledger)
      (should-not (romacs-live--image-part)))))

(ert-deftest romacs-live-a-deleted-file-the-build-no-longer-has-is-unloaded-whole ()
  ;; The install no longer has the file either: the unload is the whole
  ;; of it — features unprovided, definitions unbound, the ledger empty,
  ;; and a restart's image carries nothing.
  (romacs-live-tests--with fx
      `(("lisp/rlt-dn.el" . ,(romacs-live-tests--file "rlt-dn" "(defun rlt-dn-f () 1)")))
    (require 'rlt-dn)
    (romacs-live-tests--edit fx "lisp/rlt-dn.el" (romacs-live-tests--file "rlt-dn" "(defun rlt-dn-f () 2)"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-dn-f) 2))
    ;; The build loses the file too: nothing to load back.
    (delete-file (expand-file-name "lisp/rlt-dn.el" (plist-get fx :build)))
    (delete-file (expand-file-name "lisp/rlt-dn.el" (plist-get fx :src)))
    (let ((report (romacs-live-tests--update fx)))
      (should-not (plist-get report :refusals))
      (should-not (plist-get report :failed))
      (let ((row (romacs-live-tests--row report "lisp/rlt-dn.el")))
        (should (eq (plist-get row :action) 'deleted))
        (should (plist-get row :unloaded)))
      (should-not (fboundp 'rlt-dn-f))
      (should-not (featurep 'rlt-dn))
      (should-not (cl-some (lambda (e) (and (stringp (car e)) (string-suffix-p "rlt-dn.el" (car e)))) load-history))
      (should-not romacs-live-ledger)
      (should-not (romacs-live--image-part)))))

(ert-deftest romacs-live-a-surviving-dependent-refuses-the-deletion ()
  ;; A loaded library requires the deleted file's feature and is not
  ;; deleted with it: `unload-feature' refuses such a deletion, and the
  ;; update refuses it whole — nothing changes, the report says why, and
  ;; names the way out (`romacs-session-reset').
  (romacs-live-tests--with fx
      `(("lisp/rlt-dr.el" . ,(romacs-live-tests--file "rlt-dr" "(defun rlt-dr-f () 1)"))
        ("lisp/rlt-sd.el" . ,(romacs-live-tests--file "rlt-sd" "(require 'rlt-dr)" "(defun rlt-sd-f () (rlt-dr-f))")))
    (require 'rlt-dr)
    (require 'rlt-sd)
    (romacs-live-tests--edit fx "lisp/rlt-dr.el" (romacs-live-tests--file "rlt-dr" "(defun rlt-dr-f () 2)"))
    (romacs-live-tests--update fx)
    (delete-file (expand-file-name "lisp/rlt-dr.el" (plist-get fx :src)))
    (let ((report (romacs-live-tests--update fx)))
      (should (cl-some (lambda (r) (string-match-p "lisp/rlt-sd.el is loaded and requires" r)) (plist-get report :refusals)))
      (should (cl-some (lambda (r) (string-match-p "lisp/rlt-dr.el" r)) (plist-get report :refusals)))
      (should (cl-some (lambda (r) (string-match-p "romacs-session-reset" r)) (plist-get report :refusals)))
      (should-not (plist-get report :failed))
      ;; Nothing changed: the live copy keeps running, recorded in the ledger.
      (should (= (funcall 'rlt-dr-f) 2))
      (should (= (funcall 'rlt-sd-f) 2))
      (should (featurep 'rlt-dr))
      (should (= 1 (length (plist-get romacs-live-ledger :entries)))))))

(ert-deftest romacs-live-a-deleted-provider-of-two-features-refuses-for-both ()
  ;; The deleted file provides two features, each with a loaded user: the
  ;; refusal names both, and nothing changes.
  (romacs-live-tests--with fx
      `(("lisp/rlt-mf.el" . ,(romacs-live-tests--file "rlt-mf"
                                                      "(provide 'rlt-mf-one)" "(provide 'rlt-mf-two)" "(defun rlt-mf-f () 1)"))
        ("lisp/rlt-m1.el" . ,(romacs-live-tests--file "rlt-m1" "(require 'rlt-mf-one \"rlt-mf\")" "(defun rlt-m1-f () (rlt-mf-f))"))
        ("lisp/rlt-m2.el" . ,(romacs-live-tests--file "rlt-m2" "(require 'rlt-mf-two \"rlt-mf\")" "(defun rlt-m2-f () (rlt-mf-f))")))
    (require 'rlt-m1)
    (require 'rlt-m2)
    (should (featurep 'rlt-mf-one))
    (should (featurep 'rlt-mf-two))
    (should (= (funcall 'rlt-m1-f) 1))
    (romacs-live-tests--edit fx "lisp/rlt-mf.el"
                             (romacs-live-tests--file "rlt-mf"
                                 "(provide 'rlt-mf-one)" "(provide 'rlt-mf-two)" "(defun rlt-mf-f () 2)"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-mf-f) 2))
    (should (= (funcall 'rlt-m1-f) 2))
    (delete-file (expand-file-name "lisp/rlt-mf.el" (plist-get fx :src)))
    (let ((report (romacs-live-tests--update fx)))
      (should (cl-some (lambda (r) (string-match-p "lisp/rlt-m1.el is loaded and requires" r)) (plist-get report :refusals)))
      (should (cl-some (lambda (r) (string-match-p "lisp/rlt-m2.el is loaded and requires" r)) (plist-get report :refusals)))
      (should (= (funcall 'rlt-mf-f) 2))
      (should (= 1 (length (plist-get romacs-live-ledger :entries)))))))

(ert-deftest romacs-live-dependents-deleted-with-their-provider-all-unload ()
  ;; Two loaded libraries depend on one deleted file, and the update
  ;; deletes them all: the deletion is one, no refusal, and the build's
  ;; implementations are back for all three; the ledger is empty.
  (romacs-live-tests--with fx
      `(("lisp/rlt-ft.el" . ,(romacs-live-tests--file "rlt-ft" "(defun rlt-ft-f () 1)"))
        ("lisp/rlt-fa.el" . ,(romacs-live-tests--file "rlt-fa" "(require 'rlt-ft)" "(defun rlt-fa-f () (rlt-ft-f))"))
        ("lisp/rlt-fb.el" . ,(romacs-live-tests--file "rlt-fb" "(require 'rlt-ft)" "(defun rlt-fb-f () (rlt-ft-f))")))
    (require 'rlt-fa)
    (require 'rlt-fb)
    (dolist (n '(2 3))
      (romacs-live-tests--edit fx "lisp/rlt-ft.el" (romacs-live-tests--file "rlt-ft" (format "(defun rlt-ft-f () %d)" n)))
      (romacs-live-tests--edit fx "lisp/rlt-fa.el" (romacs-live-tests--file "rlt-fa" "(require 'rlt-ft)" (format "(defun rlt-fa-f () (rlt-ft-f))")))
      (romacs-live-tests--edit fx "lisp/rlt-fb.el" (romacs-live-tests--file "rlt-fb" "(require 'rlt-ft)" (format "(defun rlt-fb-f () (rlt-ft-f))")))
      (romacs-live-tests--update fx))
    (should (= (funcall 'rlt-fa-f) 3))
    (dolist (name '("lisp/rlt-ft.el" "lisp/rlt-fa.el" "lisp/rlt-fb.el"))
      (delete-file (expand-file-name name (plist-get fx :src))))
    (let ((report (romacs-live-tests--update fx)))
      (should-not (plist-get report :refusals))
      (should-not (plist-get report :failed))
      (should (= (funcall 'rlt-ft-f) 1))
      (should (= (funcall 'rlt-fa-f) 1))
      (should (= (funcall 'rlt-fb-f) 1))
      (should-not romacs-live-ledger))))

(ert-deftest romacs-live-deleted-files-unload-dependents-first ()
  ;; The plan orders the deleted files for unloading as the reverse of
  ;; their load order: a dependent before the file it depends on, so the
  ;; unload of a dependency never faces a loaded dependent (which would
  ;; have to be forced past, or refused).  `romacs-live-plan''s
  ;; `:deleted' says the order.
  (romacs-live-tests--with fx
      `(("lisp/rlt-uo-a.el" . ,(romacs-live-tests--file "rlt-uo-a" "(defun rlt-uo-a-f () 1)"))
        ("lisp/rlt-uo-b.el" . ,(romacs-live-tests--file "rlt-uo-b" "(require 'rlt-uo-a)" "(defun rlt-uo-b-f () (rlt-uo-a-f))"))
        ("lisp/rlt-uo-c.el" . ,(romacs-live-tests--file "rlt-uo-c" "(require 'rlt-uo-b)" "(defun rlt-uo-c-f () (rlt-uo-b-f))")))
    (require 'rlt-uo-c)
    (should (= (funcall 'rlt-uo-c-f) 1))
    (dolist (name '("lisp/rlt-uo-a.el" "lisp/rlt-uo-b.el" "lisp/rlt-uo-c.el"))
      (delete-file (expand-file-name name (plist-get fx :src))))
    (let* ((roots (romacs-live--lisp-roots (plist-get (romacs-live-build) :root)))
           (plan (romacs-live-plan (romacs-live-survey (romacs-live--request (list :kind 'worktree :directory (plist-get fx :src))))
                                   (romacs-live--loaded roots))))
      (should-not (plist-get plan :refusals))
      (should (equal (mapcar (lambda (r) (plist-get r :path)) (plist-get plan :deleted))
                     '("lisp/rlt-uo-c.el" "lisp/rlt-uo-b.el" "lisp/rlt-uo-a.el"))))))

(ert-deftest romacs-live-a-multi-level-deleted-chain-unloads-clean ()
  ;; Four levels of require, all deleted together: the plan's `:deleted'
  ;; order is the load order reversed (the last to load unloads first),
  ;; and the update ends with the build's implementations back and the
  ;; ledger empty.
  (romacs-live-tests--with fx
      `(("lisp/rlt-lv-a.el" . ,(romacs-live-tests--file "rlt-lv-a" "(defun rlt-lv-a-f () 1)"))
        ("lisp/rlt-lv-b.el" . ,(romacs-live-tests--file "rlt-lv-b" "(require 'rlt-lv-a)" "(defun rlt-lv-b-f () (rlt-lv-a-f))"))
        ("lisp/rlt-lv-c.el" . ,(romacs-live-tests--file "rlt-lv-c" "(require 'rlt-lv-b)" "(defun rlt-lv-c-f () (rlt-lv-b-f))"))
        ("lisp/rlt-lv-d.el" . ,(romacs-live-tests--file "rlt-lv-d" "(require 'rlt-lv-c)" "(defun rlt-lv-d-f () (rlt-lv-c-f))")))
    (require 'rlt-lv-d)
    (romacs-live-tests--edit fx "lisp/rlt-lv-d.el" (romacs-live-tests--file "rlt-lv-d" "(require 'rlt-lv-c)" "(defun rlt-lv-d-f () 9)"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-lv-d-f) 9))
    (dolist (name '("lisp/rlt-lv-a.el" "lisp/rlt-lv-b.el" "lisp/rlt-lv-c.el" "lisp/rlt-lv-d.el"))
      (delete-file (expand-file-name name (plist-get fx :src))))
    (let* ((roots (romacs-live--lisp-roots (plist-get (romacs-live-build) :root)))
           (plan (romacs-live-plan (romacs-live-survey (romacs-live--request (list :kind 'worktree :directory (plist-get fx :src))))
                                   (romacs-live--loaded roots))))
      (should-not (plist-get plan :refusals))
      (should (equal (mapcar (lambda (r) (plist-get r :path)) (plist-get plan :deleted))
                     '("lisp/rlt-lv-d.el" "lisp/rlt-lv-c.el" "lisp/rlt-lv-b.el" "lisp/rlt-lv-a.el")))
      (should-not (plist-get (romacs-live-tests--update fx) :failed))
      (should (= (funcall 'rlt-lv-a-f) 1))
      (should (= (funcall 'rlt-lv-b-f) 1))
      (should (= (funcall 'rlt-lv-c-f) 1))
      (should (= (funcall 'rlt-lv-d-f) 1))
      (should-not romacs-live-ledger))))

(ert-deftest romacs-live-deleted-files-that-depend-in-a-circle-are-refused ()
  ;; The update deletes two files that require each other: no order
  ;; unloads them (each keeps a loaded dependent), so the plan refuses,
  ;; and nothing changes.
  (romacs-live-tests--with fx
      `(("lisp/rlt-cy-a.el" . ,(romacs-live-tests--file "rlt-cy-a" "(defun rlt-cy-a-f () 1)"))
        ("lisp/rlt-cy-b.el" . ,(romacs-live-tests--file "rlt-cy-b" "(require 'rlt-cy-a)" "(defun rlt-cy-b-f () (rlt-cy-a-f))")))
    (require 'rlt-cy-b)
    (romacs-live-tests--edit fx "lisp/rlt-cy-a.el"
                             (romacs-live-tests--file "rlt-cy-a" "(require 'rlt-cy-b)" "(defun rlt-cy-a-f () 2)"))
    (romacs-live-tests--update fx)
    ;; Both live: a requires b and b requires a.
    (should (= (funcall 'rlt-cy-a-f) 2))
    (dolist (name '("lisp/rlt-cy-a.el" "lisp/rlt-cy-b.el"))
      (delete-file (expand-file-name name (plist-get fx :src))))
    (let* ((report (romacs-live-tests--update fx))
           (refusal (car (cl-remove-if-not (lambda (r) (string-match-p "circle" r)) (plist-get report :refusals)))))
      (should (string-match-p "lisp/rlt-cy-a.el" refusal))
      (should (string-match-p "lisp/rlt-cy-b.el" refusal))
      (should (= (funcall 'rlt-cy-a-f) 2))
      (should (= (funcall 'rlt-cy-b-f) 2))
      (should (= 1 (length (plist-get romacs-live-ledger :entries)))))))

(ert-deftest romacs-live-a-feature-two-files-provide-is-ambiguous ()
  ;; A deleted file's feature is also provided by a loaded file that the
  ;; update does not delete: neither file owns it, and an unload would
  ;; take it from the other, so the update refuses.
  (romacs-live-tests--with fx
      `(("lisp/rlt-am-a.el" . ,(romacs-live-tests--file "rlt-am-a" "(defun rlt-am-a-f () 1)"))
        ("lisp/rlt-am-b.el" . ,(romacs-live-tests--file "rlt-am-b" "(provide 'rlt-am-shared)" "(defun rlt-am-b-f () 1)")))
    (require 'rlt-am-a)
    (require 'rlt-am-b)
    (romacs-live-tests--edit fx "lisp/rlt-am-a.el"
                             (romacs-live-tests--file "rlt-am-a" "(provide 'rlt-am-shared)" "(defun rlt-am-a-f () 2)"))
    (romacs-live-tests--update fx)
    (should (featurep 'rlt-am-shared))
    (delete-file (expand-file-name "lisp/rlt-am-a.el" (plist-get fx :src)))
    (let ((report (romacs-live-tests--update fx)))
      (should (cl-some (lambda (r) (string-match-p "rlt-am-shared" r)) (plist-get report :refusals)))
      (should (cl-some (lambda (r) (string-match-p "also provided" r)) (plist-get report :refusals)))
      (should (= (funcall 'rlt-am-a-f) 2))
      (should (= 1 (length (plist-get romacs-live-ledger :entries)))))))

(ert-deftest romacs-live-a-file-that-provides-nothing-unloads-and-says-no-more ()
  ;; A file need not provide a feature: it unloads like any other.  But
  ;; the dependency analysis has nothing to see — a library that calls
  ;; it (which cannot `require' it) is not a dependent the deletion could
  ;; refuse for, and the call breaks.  The update cannot know such a
  ;; user; that is the limitation, and it is not hidden.
  (romacs-live-tests--with fx
      `(("lisp/rlt-np-u.el" . ,(concat ";;; rlt-np-u.el --- a fixture  -*- lexical-binding: t -*-\n"
                                       "(defun rlt-np-u-f () 1)\n"))
        ("lisp/rlt-np-v.el" . ,(romacs-live-tests--file "rlt-np-v" "(defun rlt-np-v-f () (rlt-np-u-f))")))
    (load "rlt-np-u" nil t)
    (require 'rlt-np-v)
    (should (= (funcall 'rlt-np-v-f) 1))
    (romacs-live-tests--edit fx "lisp/rlt-np-u.el" (concat ";;; rlt-np-u.el --- a fixture  -*- lexical-binding: t -*-\n"
                                                           "(defun rlt-np-u-f () 2)\n"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-np-u-f) 2))
    ;; The build no longer has the file: the unload is the whole of it.
    (delete-file (expand-file-name "lisp/rlt-np-u.el" (plist-get fx :build)))
    (delete-file (expand-file-name "lisp/rlt-np-u.el" (plist-get fx :src)))
    (let ((report (romacs-live-tests--update fx)))
      (should-not (plist-get report :refusals))
      (should-not (plist-get report :failed))
      (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-np-u.el") :action) 'deleted))
      (should-not (fboundp 'rlt-np-u-f))
      (should-not romacs-live-ledger)
      ;; The library that uses it at runtime had nothing to require: the
      ;; analysis could not see it, so the call breaks (`void-function').
      (should-error (funcall 'rlt-np-v-f) :type 'void-function))))

;;;; End-to-end: delete a live override and restore the installed build

(ert-deftest romacs-live-deleted-file-fully-retired-across-restart ()
  "A live override that the source deletes is unloaded, the build's
implementation returns, and no restart image replays it.
This walks the whole path: build -> live edit -> delete -> unload ->
ledger/image retirement -> a successor restoring the image."
  (romacs-live-tests--with fx
      `(("lisp/rlt-e2e.el" . ,(romacs-live-tests--file "rlt-e2e" "(defun rlt-e2e-f () 1)")))
    ;; 1-2. A build containing the file; load it from that build.
    (require 'rlt-e2e)
    (should (= (funcall 'rlt-e2e-f) 1))
    ;; 3-6. Modify the source, update: the live implementation is active
    ;; and its ledger entry is present.
    (romacs-live-tests--edit fx "lisp/rlt-e2e.el"
                             (romacs-live-tests--file "rlt-e2e" "(defun rlt-e2e-f () 2)"
                                                      "(defun rlt-e2e-live-only () 9)"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-e2e-f) 2))
    (should (romacs-live--entry "lisp/rlt-e2e.el"))
    ;; Capture the image part while the override is still live: this is
    ;; what a successor would have restored had the delete not retired it.
    (let ((stale-image (romacs-live--image-part)))
      (should stale-image)
      ;; 7-10. Delete the source file, update again: it unloads properly and
      ;; the build's implementation returns.
      (delete-file (expand-file-name "lisp/rlt-e2e.el" (plist-get fx :src)))
      (let ((report (romacs-live-tests--update fx)))
        (should-not (plist-get report :refusals))
        (should-not (plist-get report :failed))
        (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-e2e.el") :action) 'deleted))
        (should (= (funcall 'rlt-e2e-f) 1))
        (should-not (fboundp 'rlt-e2e-live-only)))
      ;; 11-13. The ledger entry retires; load-path no longer points to an
      ;; obsolete live copy; the image part has no retired entry.
      (should-not (romacs-live--entry "lisp/rlt-e2e.el"))
      (should-not (romacs-live--image-part))
      (dolist (dir load-path)
        (should-not (and (stringp dir) (string-match-p "rlt-e2e" dir))))
      ;; 14-15. A fresh successor session restores the image this session
      ;; carries: the retired entry is not in it, so the stale override is
      ;; not replayed and the build's implementation is what remains.
      (let* ((image (romacs-live--image-part))
             (successor-report (and image (romacs-live-tests--restart (cdr image)))))
        (should-not image)
        (should-not (and successor-report (plist-get successor-report :failed)))
        (should (= (funcall 'rlt-e2e-f) 1))
        (should-not (fboundp 'rlt-e2e-live-only))))))

(provide 'romacs-live-tests)
;;; romacs-live-tests.el ends here
