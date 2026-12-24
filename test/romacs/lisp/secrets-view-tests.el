;;; secrets-view-tests.el --- The Secret Service's items as a tree  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'secrets-view)

(defconst secrets-view-tests--password "hunter2-the-fake"
  "The only password there is.")

;; Each collection is (PATH LABEL ITEM...), an item (PATH LABEL SECRET).
(defvar secrets-view-tests--service
  `(("/c/login" "Login" ("/c/login/1" "mail" ,secrets-view-tests--password) ("/c/login/2" "web" ,secrets-view-tests--password))
    ("/c/empty" "Empty"))
  "What the fake service has.")

(defvar secrets-view-tests--deleted nil
  "The paths of what the fake service was told to delete.")

(defvar secrets-view-tests--asked 0
  "How many passwords the fake service gave.")

(defun secrets-view-tests--item (path)
  "The service's item at PATH."
  (cl-some (lambda (collection) (assoc path (cddr collection))) secrets-view-tests--service))

(defun secrets-view-tests--property (_bus _service path _interface property)
  "PROPERTY of what the fake service has at PATH."
  (let ((collection (assoc path secrets-view-tests--service)) (item (secrets-view-tests--item path)))
    (pcase property
      ("Collections" (mapcar #'car secrets-view-tests--service))
      ("Items" (mapcar #'car (cddr collection)))
      ("Label" (nth 1 (or collection item)))
      ("Attributes" `(("user" "joe") ("service" ,(file-name-nondirectory path)))))))

(defun secrets-view-tests--call (_bus _service path _interface method &rest _)
  "The answer of the fake service's object at PATH to METHOD."
  (pcase method
    ("ReadAlias" "/")
    ("Unlock" '(nil "/"))
    ("Delete" (push path secrets-view-tests--deleted) "/")
    ("GetSecret" (cl-incf secrets-view-tests--asked)
     (list nil nil (string-to-list (nth 2 (secrets-view-tests--item path)))))))

(defmacro secrets-view-tests--with-service (&rest body)
  "Evaluate BODY with the fake service for the real one."
  (declare (debug t))
  `(let ((secrets-view-tests--asked 0) (secrets-view-tests--deleted nil)
         (secrets-enabled t) (secrets-collection-paths nil))
     (cl-letf (((symbol-function 'dbus-get-property) #'secrets-view-tests--property)
               ((symbol-function 'dbus-call-method) #'secrets-view-tests--call)
               ((symbol-function 'dbus-byte-array-to-string) (lambda (bytes &rest _) (concat bytes))))
       ,@body)))

(defmacro secrets-view-tests--with-view (&rest body)
  "Evaluate BODY in a view of the fake service."
  (declare (debug t))
  `(secrets-view-tests--with-service
    (save-window-excursion
      (secrets-show-secrets)
      (unwind-protect (with-current-buffer "*Secrets*" ,@body) (kill-buffer "*Secrets*")))))

(defun secrets-view-tests--key (key)
  "Run what KEY runs here, as the command loop does."
  (setq last-nonmenu-event nil)
  (call-interactively (key-binding (kbd key)))
  (run-hooks 'post-command-hook))

(defun secrets-view-tests--holds-p ()
  "Whether the whole buffer has the password in text, properties or undo."
  (save-restriction
    (widen)
    (string-search secrets-view-tests--password
                   (let ((print-circle t))
                     (prin1-to-string (list (buffer-string) buffer-undo-list
                                            (mapcar #'overlay-properties (overlays-in (point-min) (point-max)))))))))

(ert-deftest secrets-view-opens-an-item-without-reading-its-password ()
  (secrets-view-tests--with-view
   (secrets-view-tests--key "TAB")
   (secrets-view-tests--key "n")
   (secrets-view-tests--key "RET")
   (should (string-match-p "^      user +joe\n      service +1\n" (buffer-string)))
   (should (string-match-p "^      password +•" (buffer-string)))
   (secrets-view-tests--key "<backtab>")
   (secrets-view-tests--key "<backtab>")
   (should (= secrets-view-tests--asked 0))
   (should-not (secrets-view-tests--holds-p))))

(ert-deftest secrets-view-shows-a-password-only-while-point-is-in-its-item ()
  (secrets-view-tests--with-view
   (secrets-view-tests--key "<backtab>")
   (dolist (leave '("v" "TAB" "n" "p" "<backtab>" "g"))
     (ert-info (leave :prefix "Leaving by: ")
       (goto-char (point-min))
       (when (romacs-section-hidden (romacs-sections-at)) (secrets-view-tests--key "TAB"))
       (secrets-view-tests--key "n")
       (secrets-view-tests--key "v")
       (should (secrets-view-tests--holds-p))
       (should (romacs-secret-string-p (buffer-string)))
       (secrets-view-tests--key leave)
       (should-not (secrets-view-tests--holds-p))))))

(ert-deftest secrets-view-hides-a-password-its-buffer-is-buried-with ()
  (secrets-view-tests--with-view
   (secrets-view-tests--key "TAB")
   (secrets-view-tests--key "n")
   (dolist (leave (list (lambda () (call-interactively (key-binding (kbd "q"))))
                        (lambda () (delete-other-windows) (switch-to-buffer "*scratch*"))))
     (pop-to-buffer "*Secrets*")
     (secrets-view-tests--key "v")
     (should (secrets-view-tests--holds-p))
     (funcall leave)
     ;; The next command ends in another buffer.
     (with-temp-buffer (run-hooks 'post-command-hook))
     (should-not (secrets-view-tests--holds-p))
     (should-not (memq #'secrets--hide-left (default-value 'post-command-hook))))))

(ert-deftest secrets-view-return-on-the-password-shows-it ()
  (secrets-view-tests--with-view
   (secrets-view-tests--key "TAB")
   (secrets-view-tests--key "n")
   (secrets-view-tests--key "TAB")
   (search-forward "password")
   (secrets-view-tests--key "RET")
   (should (string-match-p (concat "^      password +" secrets-view-tests--password "\n") (buffer-string)))
   (should-error (progn (goto-char (point-min)) (secrets-view-tests--key "v")) :type 'user-error)))

(ert-deftest secrets-view-hides-a-password-narrowed-away-from ()
  (secrets-view-tests--with-view
   (dolist (narrow (list (lambda () (narrow-to-region (point-min) (progn (goto-char (point-min)) (pos-eol))))
                         (lambda () (goto-char (point-max)) (narrow-to-region (pos-bol 0) (point)))
                         ;; Point stays in the item, whose password is outside.
                         (lambda () (narrow-to-region (pos-bol) (pos-eol)))))
     (secrets-view-tests--key "g")
     (secrets-view-tests--key "TAB")
     (secrets-view-tests--key "n")
     (secrets-view-tests--key "v")
     (should (secrets-view-tests--holds-p))
     (funcall narrow)
     (run-hooks 'post-command-hook)
     (when (secrets-view-tests--holds-p)
       (should (memq #'secrets--hide-left (default-value 'post-command-hook)))
       (secrets-view-tests--key "v"))
     (should-not (secrets-view-tests--holds-p))
     (should-not (memq #'secrets--hide-left (default-value 'post-command-hook)))
     (widen))))

(ert-deftest secrets-view-tells-items-and-collections-of-one-label-apart ()
  (let ((secrets-view-tests--service
         '(("/c/1" "Login" ("/c/1/a" "mail" "first-secret") ("/c/1/b" "mail" "second-secret"))
           ("/c/2" "Login" ("/c/2/c" "mail" "third-secret")))))
    (secrets-view-tests--with-view
     (secrets-view-tests--key "<backtab>")
     (dolist (expected '(("a" . "first-secret") ("b" . "second-secret") ("c" . "third-secret")))
       (search-forward "mail")
       (secrets-view-tests--key "v")
       (should (string-match-p (format "^      password +%s\n      user +joe\n      service +%s\n" (cdr expected) (car expected))
                               (buffer-string)))))))

(ert-deftest secrets-a-label-that-is-another-s-path-names-its-own ()
  (let ((secrets-view-tests--service
         '(("/c/1" "Login" ("/c/1/a" "mail" "first-secret"))
           ("/c/2" "/c/1" ("/c/2/b" "/c/2/c" "second-secret") ("/c/2/c" "web" "third-secret")))))
    (secrets-view-tests--with-service
     (secrets-delete-collection "/c/1")
     (should (equal secrets-view-tests--deleted '("/c/2"))))
    ;; The view shows each where it is.
    (secrets-view-tests--with-view
     (secrets-view-tests--key "<backtab>")
     (dolist (expected '(("mail" . "first-secret") ("/c/2/c" . "second-secret") ("web" . "third-secret")))
       (goto-char (point-min))
       (search-forward (concat "▸ " (car expected)))
       (secrets-view-tests--key "v")
       (should (string-match-p (concat "^      password +" (cdr expected) "\n") (buffer-string)))))))

(ert-deftest secrets-view-hides-a-password-folded-with-its-collection ()
  (dolist (narrow (list #'ignore (lambda () (narrow-to-region (pos-bol) (point-max)))))
    (secrets-view-tests--with-view
     (secrets-view-tests--key "<backtab>")
     (search-forward "mail")
     (secrets-view-tests--key "v")
     (should (secrets-view-tests--holds-p))
     (funcall narrow)
     (secrets-view-tests--key "<backtab>")
     (should-not (secrets-view-tests--holds-p))
     (widen)
     (secrets-view-tests--key "<backtab>")
     (should-not (secrets-view-tests--holds-p)))))

(ert-deftest secrets-view-shows-and-hides-an-empty-password ()
  (let ((secrets-view-tests--service '(("/c" "Login" ("/c/a" "mail" "")))))
    (secrets-view-tests--with-view
     (secrets-view-tests--key "TAB")
     (secrets-view-tests--key "n")
     (dolist (shows '("empty" "•+" "empty" "•+"))
       (secrets-view-tests--key "v")
       (should (string-match-p (format "^      password +%s\n" shows) (buffer-string)))))))

(ert-deftest secrets-lookup-loads-no-display-code ()
  "auth-source and the service's API alone bring in no user interface."
  (with-temp-buffer
    (call-process (expand-file-name invocation-name invocation-directory) nil t nil "-Q" "--batch" "--eval"
                  (prin1-to-string
                   '(let ((before (copy-sequence features)))
                      (require 'auth-source) (require 'secrets)
                      (princ (format "NEW %S" (seq-difference features before))))))
    (goto-char (point-min))
    (should (re-search-forward "^NEW (.*\\_<secrets\\_>" nil t))
    (should-not (string-match-p "romacs-\\(ui\\|tree\\|sections\\|key-hint\\)\\|secrets-view"
                                (buffer-substring (line-beginning-position) (point-max))))))

;;; secrets-view-tests.el ends here
