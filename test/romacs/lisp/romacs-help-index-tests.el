;;; romacs-help-index-tests.el --- The index of definitions help does not see yet -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(require 'help-fns)
(require 'romacs-help-index)

(defconst romacs-help-index-tests--function-p
  (lambda (f) (or (fboundp f) (get f 'function-documentation)))
  "describe-function's predicate.")

(defconst romacs-help-index-tests--command-p #'commandp
  "describe-command's predicate.")

(defconst romacs-help-index-tests--variable-p
  (lambda (v) (or (get v 'variable-documentation) (and (not (keywordp v)) (boundp v))))
  "describe-variable's predicate, without its buffer.")

(defconst romacs-help-index-tests--symbol-p
  (lambda (s) (or (fboundp s) (boundp s) (facep s)))
  "What describe-symbol's backends accept.")

(defmacro romacs-help-index-tests--with-index (libraries &rest body)
  "Run BODY with the index of LIBRARIES (strings), none loaded yet, made
as a worker makes it, kept in a fresh cache file bound to `cache'."
  (declare (indent 1))
  `(let* ((cache (make-temp-file "romacs-help-index-cache-"))
          (romacs-help-index nil))
     (unwind-protect
         (progn
           (dolist (library ,libraries) (should-not (featurep (intern library))))
           (setq romacs-help-index (romacs-help-index-build ,libraries load-path cache))
           ,@body)
       (delete-file cache))))

(defun romacs-help-index-tests--read (name pred)
  "A help prompt over PRED returning NAME, as its completing read does."
  (let ((completing-read-function (lambda (&rest _) name)))
    (completing-read "Describe: " #'help--symbol-completion-table pred t)))

(ert-deftest romacs-help-index-reads-definitions-by-kind ()
  "The index has each definition by kind, commands apart, and making it
loads none of the libraries."
  (romacs-help-index-tests--with-index '("battery" "apropos" "imenu" "python")
    (should (equal (gethash "battery-echo-area-format" romacs-help-index) '((variable . "battery"))))
    (should (assq 'command (gethash "battery" romacs-help-index)))
    (should (assq 'function (gethash "battery" romacs-help-index)))
    (should-not (assq 'command (gethash "battery--files" romacs-help-index)))
    ;; A lambda in its body is interactive, the function is not.
    (should (gethash "imenu--create-keymap" romacs-help-index))
    (should-not (assq 'command (gethash "imenu--create-keymap" romacs-help-index)))
    (should (equal (gethash "imenu-sort-function" romacs-help-index) '((variable . "imenu"))))
    (should (assq 'variable (gethash "python-base-mode-map" romacs-help-index)))
    (should (equal (gethash "apropos-keybinding" romacs-help-index) '((face . "apropos"))))
    (should-not (featurep 'battery))))

(ert-deftest romacs-help-index-reads-shorthands ()
  "The index has a definition by the name `read-symbol-shorthands' make."
  (let ((dir (make-temp-file "romacs-help-index-" t))
        (cache (make-temp-file "romacs-help-index-cache-")))
    (unwind-protect
        (let ((file (expand-file-name "rhi-short.el" dir)))
          (with-temp-file file
            (insert "(defun rs-decode () nil)\n\n;; Local Variables:\n"
                    ";; read-symbol-shorthands: ((\"rs-\" . \"rhi-short--\"))\n;; End:\n"))
          (let ((index (romacs-help-index-build '("rhi-short") (list dir) cache)))
            (should (gethash "rhi-short--decode" index))
            (should-not (gethash "rs-decode" index))))
      (delete-directory dir t)
      (delete-file cache))))

(ert-deftest romacs-help-index-keeps-and-renews-its-cache ()
  "The index is read from its cache while no source changed, and read
from the sources again once one did."
  (let ((dir (make-temp-file "romacs-help-index-" t))
        (cache (make-temp-file "romacs-help-index-cache-")))
    (unwind-protect
        (let ((file (expand-file-name "rhi-probe.el" dir)) (path (list dir)))
          (with-temp-file file (insert "(defun rhi-probe-one () nil)\n"))
          (should (gethash "rhi-probe-one" (romacs-help-index-build '("rhi-probe") path cache)))
          (let ((key (romacs-help-index--key (romacs-help-index--sources '("rhi-probe") path))))
            (should (romacs-help-index--read-cache cache key)))
          ;; Another version of the code that reads the sources makes
          ;; another key: the cache is stale.
          (let ((romacs-help-index--file file))
            (should-not (romacs-help-index--read-cache
                         cache (romacs-help-index--key (romacs-help-index--sources '("rhi-probe") path)))))
          (with-temp-file file (insert "(defun rhi-probe-two () nil)\n"))
          (set-file-times file (time-add nil 5))
          (let ((index (romacs-help-index-build '("rhi-probe") path cache)))
            (should (gethash "rhi-probe-two" index))
            (should-not (gethash "rhi-probe-one" index))))
      (delete-directory dir t)
      (delete-file cache))))

(ert-deftest romacs-help-index-offers-unloaded-definitions-by-kind ()
  "Help lists an unloaded library's definitions of the kinds its prompt
accepts, C-h x its commands alone, and loads no file."
  (romacs-help-index-tests--with-index '("battery" "apropos")
    (let ((history (length load-history))
          (complete (lambda (input pred) (all-completions input #'help--symbol-completion-table pred))))
      (should (member "battery--files" (funcall complete "battery-" romacs-help-index-tests--function-p)))
      (should-not (member "battery-echo-area-format" (funcall complete "battery-" romacs-help-index-tests--function-p)))
      (should (member "battery-echo-area-format" (funcall complete "battery-" romacs-help-index-tests--variable-p)))
      (should (member "battery" (funcall complete "battery" romacs-help-index-tests--command-p)))
      (should-not (member "battery--files" (funcall complete "battery-" romacs-help-index-tests--command-p)))
      (should (member "apropos-keybinding" (funcall complete "apropos-" romacs-help-index-tests--symbol-p)))
      (should-not (member "apropos-keybinding" (funcall complete "apropos-" romacs-help-index-tests--function-p)))
      (should (test-completion "battery--files" #'help--symbol-completion-table
                               romacs-help-index-tests--function-p))
      (should (= (length load-history) history))
      (should-not (featurep 'battery)))))

(ert-deftest romacs-help-index-loads-what-a-prompt-returns ()
  "A help prompt returning a name only the index knows loads its library,
though nothing has interned the name yet; one that quits loads none; C-h v
on an indexed variable whose name is a function too loads its library."
  (romacs-help-index-tests--with-index '("align" "two-column")
    ;; Made here, so the reader interns no symbol of these names.
    (let ((name (concat "align-adjust-col" "-for-rule")))
      (should-not (intern-soft name))
      (let ((completing-read-function (lambda (&rest _) (signal 'quit nil))))
        (should (eq (condition-case nil
                        (completing-read "Describe: " #'help--symbol-completion-table
                                         romacs-help-index-tests--function-p t)
                      (quit 'quit))
                    'quit)))
      (should-not (featurep 'align))
      (should (equal (romacs-help-index-tests--read name romacs-help-index-tests--function-p) name))
      (should (featurep 'align))
      (should (fboundp (intern name))))
    (let* ((name (concat "2C-beyond-fill" "-column")) (symbol (intern name)))
      (defalias symbol #'ignore)
      (unwind-protect
          (progn
            (romacs-help-index-tests--read name romacs-help-index-tests--variable-p)
            (should (featurep 'two-column))
            (should (boundp symbol)))
        (fmakunbound symbol)))))

(defmacro romacs-help-index-tests--with-requests (&rest body)
  "Run BODY recording the libraries and path sent to workers in `requests'."
  (declare (indent 0))
  `(let ((noninteractive nil) (romacs-help-index--asked nil)
         (romacs-help-index--future nil) (romacs-help-index--taking nil)
         (romacs-help-index-last-error nil)
         (definition-prefixes (make-hash-table :test 'equal))
         (requests nil))
     (cl-letf (((symbol-function 'isolate-main-p) (lambda () t))
               ((symbol-function 'isolate-spawn)
                (lambda (_function libraries path &rest _args)
                  (push (list libraries path) requests)))
               ((symbol-function 'isolate-on-done) #'ignore))
       ,@body
       (should-not romacs-help-index-last-error))))

(ert-deftest romacs-help-index-requests-track-library-names ()
  "A different library needs an index even when the count stays fixed."
  (romacs-help-index-tests--with-requests
    (puthash "rhi-" '("rhi-old") definition-prefixes)
    (romacs-help-index-request)
    (puthash "rhi-" (list (copy-sequence "rhi-new")) definition-prefixes)
    (romacs-help-index-request)
    (aset (car (gethash "rhi-" definition-prefixes)) 4 ?f)
    (romacs-help-index-request)
    (romacs-help-index-request)
    (should (equal (mapcar #'car requests) '(("rhi-few") ("rhi-new") ("rhi-old"))))))

(ert-deftest romacs-help-index-requests-track-path-edits ()
  "Removing a middle directory changes the search even with the same head."
  (romacs-help-index-tests--with-requests
    (let ((load-path (list "/first" "/middle" (copy-sequence "/last"))))
      (romacs-help-index-request)
      (setq load-path (delete "/middle" load-path))
      (romacs-help-index-request)
      (aset (cadr load-path) 1 ?p)
      (romacs-help-index-request)
      (should (equal (mapcar #'cadr requests)
                     '(("/first" "/past") ("/first" "/last")
                       ("/first" "/middle" "/last")))))))

(ert-deftest romacs-help-index-requests-resolve-local-directories ()
  "Only directory-dependent paths need a new job on changing buffers."
  (romacs-help-index-tests--with-requests
    (let ((load-path '("/absolute")) (default-directory "/one/"))
      (romacs-help-index-request)
      (let ((default-directory "/two/")) (romacs-help-index-request))
      (setq load-path '(nil "relative"))
      (romacs-help-index-request)
      (let ((default-directory "/two/")) (romacs-help-index-request))
      (should (equal (mapcar #'cadr requests)
                     '(("/two/" "/two/relative") ("/one/" "/one/relative")
                       ("/absolute")))))))

(defun romacs-help-index-tests--take (pieces)
  "Take the index of PIECES from a done job's frozen reply.  Return the
steps it took.  Nothing here outlives the reply."
  (let* ((future (record 'isolate-future nil 0 'done (freeze pieces) nil nil nil))
         (romacs-help-index--future future) (steps 1) next)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat function taking) (setq next (cons function taking)))))
      (romacs-help-index--done future)
      (while next
        (let ((step next))
          (setq next nil steps (1+ steps))
          (funcall (car step) (cdr step)))))
    steps))

(ert-deftest romacs-help-index-is-taken-in-steps-and-kept-as-the-sessions-own ()
  "The index read from a worker's pieces is the one the worker made.  It
takes many steps, and nothing of the reply stays once it is read."
  (let ((before (progn (garbage-collect) (mapcar #'car (romacs--frozen-regions))))
        (cache (make-temp-file "romacs-help-index-cache-"))
        (libraries '("battery" "apropos" "python"))
        (romacs-help-index nil) (romacs-help-index-last-error nil)
        (romacs-help-index--step 0.0))
    (unwind-protect
        (let ((made (romacs-help-index-build libraries load-path cache))
              (steps (romacs-help-index-tests--take
                      (romacs-help-index-pieces libraries load-path cache))))
          (should (> steps 5))
          (should-not romacs-help-index-last-error)
          (should (= (hash-table-count made) (hash-table-count romacs-help-index)))
          (maphash (lambda (name entry)
                     (should (equal (sort (copy-sequence entry) #'value<)
                                    (sort (copy-sequence (gethash name romacs-help-index)) #'value<))))
                   made)
          (garbage-collect)
          (should (equal (mapcar #'car (romacs--frozen-regions)) before)))
      (delete-file cache))))

(ert-deftest romacs-help-index-drops-a-job-another-replaced ()
  "The steps left of a job end once another job is asked for."
  (romacs-help-index-tests--with-requests
    (let* ((romacs-help-index 'kept) (romacs-help-index--step 0.0) (romacs-help-index--taking nil) left
           (old (record 'isolate-future nil 0 'done (make-list 2 "((face . \"a\") \"b\")") nil nil nil)))
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_time _repeat function taking) (setq left (cons function taking)))))
        (setq romacs-help-index--future old)
        (romacs-help-index--done old)
        (should (cadr left))
        (romacs-help-index-request)
        (funcall (car left) (cdr left))
        (should-not (cadr left))
        (should (eq romacs-help-index 'kept))))))

(ert-deftest romacs-help-index-asks-again-after-a-step-fails ()
  "A piece that cannot be read, in whichever step, ends the job: the next
listing asks again, and nothing of the reply is kept."
  (let ((romacs-help-index 'kept) (romacs-help-index--step 0.0) (romacs-help-index--taking nil)
        (romacs-help-index--asked '(("a") ("/"))) (romacs-help-index-last-error nil))
    (should (= 2 (romacs-help-index-tests--take '("((face . \"a\") \"b\")" "((face" "((face . \"a\") \"c\")"))))
    (should (eq (car romacs-help-index-last-error) 'end-of-file))
    (should-not romacs-help-index--asked)
    (should-not romacs-help-index--taking)
    (should (eq romacs-help-index 'kept))))

(ert-deftest romacs-help-index-tells-who-waits-once-it-is-whole ()
  "Not once its worker is done, when its pieces are still to be read: who
asked would find no index, and no job to wait for.  A job that failed
tells them too, and one's error keeps no other from being told."
  (dolist (case '(("((face . \"a\") \"b\")" . t) ("((face" . nil)))
    (let ((romacs-help-index nil) (romacs-help-index--step 0.0) (romacs-help-index-last-error nil)
          (romacs-help-index--taking nil) (romacs-help-index--waiting nil)
          (romacs-help-index--future t) (romacs-help-index--asked nil) (noninteractive t) (inhibit-message t) told)
      (should (eq 'pending (romacs-help-index-then (lambda () (push (and romacs-help-index t) told) (error "Mine")))))
      (should (eq 'pending (romacs-help-index-then (lambda () (push (romacs-help-index-then #'ignore) told)))))
      (romacs-help-index-tests--take (list "((face . \"c\") \"d\")" (car case)))
      (should (= 2 (length told)))
      (if (cdr case)
          (should (and (hash-table-p (car told)) (eq t (cadr told))))
        (should (equal '(nil nil) told)))
      (should-not romacs-help-index--waiting))))

(ert-deftest romacs-help-index-is-read-with-no-buffers-shorthands ()
  "The steps run in whichever buffer the user is in: a source's symbol
shorthands do not rename what the pieces hold."
  (let ((romacs-help-index nil) (romacs-help-index-last-error nil))
    (with-temp-buffer
      (setq-local read-symbol-shorthands '(("fa" . "other-fa")))
      (romacs-help-index-tests--take '("((face . \"a\") \"b\")")))
    (should-not romacs-help-index-last-error)
    (should (equal (gethash "b" romacs-help-index) '((face . "a"))))))

(defun romacs-help-index-tests--wait ()
  "Wait for the job making the index, then until its index is taken."
  (isolate-await romacs-help-index--future 60)
  (with-timeout (10 (ert-fail "The index was not taken"))
    (while romacs-help-index--taking (sleep-for 0.02)))
  nil)

(ert-deftest romacs-help-index-is-made-by-a-worker ()
  "The first help listing asks a worker for the index and returns at once;
the index arrives when the job does."
  (skip-unless (and (fboundp 'isolate-spawn) (isolate-main-p)))
  ;; A worker repeats its spawner's boot: a bare batch VM's has no GNU Lisp.
  (let ((isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot))
        (noninteractive nil) (romacs-help-index nil) (romacs-help-index--asked nil)
        (romacs-help-index--future nil) (romacs-help-index--taking nil)
        (romacs-help-index-last-error nil) (romacs-help-index--step 0.0)
        (definition-prefixes (make-hash-table :test 'equal))
        (cache (make-temp-file "romacs-help-index-cache-"))
        (before (progn (garbage-collect) (mapcar #'car (romacs--frozen-regions)))))
    (cl-letf (((symbol-function 'romacs-help-index--cache-file) (lambda () cache)))
      (unwind-protect
          (progn
            (puthash "battery-" '("battery") definition-prefixes)
            (all-completions "battery-" #'help--symbol-completion-table romacs-help-index-tests--function-p)
            ;; Its value only: ERT keeps what a `should' saw.
            (should (and romacs-help-index--future t))
            (should-not romacs-help-index)
            (romacs-help-index-tests--wait)
            (should-not romacs-help-index-last-error)
            (should (gethash "battery--files" romacs-help-index))
            (should-not (featurep 'battery))
            ;; Not even the last timer run keeps the reply.
            (garbage-collect)
            (should (equal (mapcar #'car (romacs--frozen-regions)) before)))
        (delete-file cache)))))

;;; romacs-help-index-tests.el ends here
