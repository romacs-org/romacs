;;; eglot-hierarchy-tests.el --- Call hierarchies as a tree  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'eglot)

(defun eglot-hierarchy-tests--node (name line)
  "A server's hierarchy item NAME at LINE of its own file."
  (list :name name :kind 12 :uri (concat "file:///tmp/" name ".c") :detail (concat "int " name)
        :range `(:start (:line ,line :character 0) :end (:line ,line :character 3))
        :selectionRange `(:start (:line ,line :character 0) :end (:line ,line :character 3))))

(defun eglot-hierarchy-tests--range (line)
  "A range on LINE."
  `(:start (:line ,line :character 1) :end (:line ,line :character 2)))

(defmacro eglot-hierarchy-tests--with-view (&rest body)
  "Evaluate BODY in the hierarchy of `main'.
`requests' has what the server was asked, newest first, each a list
(METHOD NAME . CALLBACKS)."
  (declare (debug t))
  `(let ((requests nil))
     (cl-letf (((symbol-function 'eglot--current-server-or-lose) (lambda () 'server))
               ((symbol-function 'jsonrpc-async-request)
                (lambda (_ method params &rest callbacks)
                  (push `(,method ,(plist-get (plist-get params :item) :name) . ,callbacks) requests))))
       (save-window-excursion
         (with-temp-buffer
           (eglot-hierarchy-mode)
           (setq eglot--hierarchy-roots (vector (eglot-hierarchy-tests--node "main" 1))
                 eglot--hierarchy-specs '((:callHierarchy/incomingCalls "← " incoming "incoming calls" "called by" :from :fromRanges)
                                          (:callHierarchy/outgoingCalls "→ " base "outgoing calls" "calls" :to :fromRanges)))
           (eglot--hierarchy-2)
           ,@body)))))

(defun eglot-hierarchy-tests--answer (request key &rest arguments)
  "Call REQUEST's KEY callback with ARGUMENTS, in some other buffer."
  (with-temp-buffer (apply (plist-get (cddr request) key) arguments)))

(ert-deftest eglot-hierarchy-inserts-children-once-every-answer-came ()
  (eglot-hierarchy-tests--with-view
   (should (equal (buffer-substring-no-properties (point-min) (point-max)) "▾ ∘ main\n"))
   (pcase-let ((`(,out ,in) requests))
     (eglot-hierarchy-tests--answer out :success-fn
                                    (vector (list :to (eglot-hierarchy-tests--node "helper" 7)
                                                  :fromRanges (vector (eglot-hierarchy-tests--range 3)))))
     (should (= (count-lines (point-min) (point-max)) 1))
     (eglot-hierarchy-tests--answer in :success-fn
                                    (vector (list :from (eglot-hierarchy-tests--node "start" 2)
                                                  :fromRanges (vector (eglot-hierarchy-tests--range 5))))))
   (should (equal (buffer-substring-no-properties (point-min) (point-max))
                  "▾ ∘ main\n  ▸ ← start\n  ▸ → helper\n"))
   ;; Point at a heading's start is on its item.
   (call-interactively (key-binding (kbd "n")))
   (should (equal (plist-get (eglot--hierarchy-node) :name) "start"))
   (should (equal (eglot-hierarchy-locus-eldoc-function #'ignore) "/tmp/start.c:3:0"))
   (let (went)
     (cl-letf (((symbol-function 'find-file-noselect) (lambda (file &rest _) (push file went) (current-buffer)))
               ((symbol-function 'eglot--goto)
                (lambda (range) (push (plist-get (plist-get range :start) :line) went))))
       (setq last-nonmenu-event nil)
       (call-interactively (key-binding (kbd "RET")))
       (call-interactively (key-binding (kbd "n")))
       (call-interactively (key-binding (kbd "RET"))))
     ;; A caller's call is in its own file, an outgoing one in the caller's.
     (should (equal (nreverse went) '("/tmp/start.c" 5 "/tmp/main.c" 3))))))

(ert-deftest eglot-hierarchy-with-nothing-under-it-is-a-leaf-unless-asking-failed ()
  (eglot-hierarchy-tests--with-view
   (dolist (request requests) (eglot-hierarchy-tests--answer request :success-fn nil))
   (should (equal (buffer-substring-no-properties (point-min) (point-max)) "· ∘ main\n"))
   (setq requests nil)
   (eglot--hierarchy-2)
   (eglot-hierarchy-tests--answer (car requests) :success-fn [])
   (eglot-hierarchy-tests--answer (cadr requests) :error-fn '(:code -1 :message "no index yet"))
   (should (string-match-p "\\`▾ ∘ main\n .*no index yet\n\\'" (buffer-string)))))

(ert-deftest eglot-hierarchy-late-answers-to-a-replaced-tree-are-dropped ()
  (eglot-hierarchy-tests--with-view
   (let ((late requests))
     (eglot-hierarchy-center-on-node)
     (dolist (request late)
       (eglot-hierarchy-tests--answer request :success-fn (vector (list :to (eglot-hierarchy-tests--node "old" 1)))))
     (should (equal (buffer-substring-no-properties (point-min) (point-max)) "▾ ∘ main\n")))))

(ert-deftest eglot-hierarchy-visits-a-callee-with-no-call-site-where-it-is-defined ()
  (dolist (sites '((:fromRanges []) nil))
    (eglot-hierarchy-tests--with-view
     (eglot-hierarchy-tests--answer (cadr requests) :success-fn nil)
     (eglot-hierarchy-tests--answer (car requests) :success-fn
                                    (vector `(:to ,(eglot-hierarchy-tests--node "helper" 7) ,@sites)))
     (call-interactively (key-binding (kbd "n")))
     (let (went)
       (cl-letf (((symbol-function 'find-file-noselect) (lambda (file &rest _) (push file went) (current-buffer)))
                 ((symbol-function 'eglot--goto)
                  (lambda (range) (push (plist-get (plist-get range :start) :line) went))))
         (setq last-nonmenu-event nil)
         (call-interactively (key-binding (kbd "RET"))))
       (should (equal (nreverse went) '("/tmp/helper.c" 7)))))))

(ert-deftest eglot-hierarchy-takes-an-answer-while-narrowed ()
  (eglot-hierarchy-tests--with-view
   (eglot-hierarchy-tests--answer (cadr requests) :success-fn
                                  (vector (list :from (eglot-hierarchy-tests--node "start" 2))))
   (eglot-hierarchy-tests--answer (car requests) :success-fn nil)
   (setq requests nil)
   (call-interactively (key-binding (kbd "n")))
   (call-interactively (key-binding (kbd "TAB")))
   (narrow-to-region (point-min) (progn (goto-char (point-min)) (pos-eol)))
   (eglot-hierarchy-tests--answer (cadr requests) :success-fn nil)
   (eglot-hierarchy-tests--answer (car requests) :success-fn (vector (list :to (eglot-hierarchy-tests--node "late" 3))))
   (should (equal (buffer-substring-no-properties (point-min) (point-max)) "▾ ∘ main"))
   (widen)
   (should (string-match-p "▾ ← start\n    . . late\n" (buffer-substring-no-properties (point-min) (point-max))))))

;;; eglot-hierarchy-tests.el ends here
