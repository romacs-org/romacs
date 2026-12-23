;;; secrets-view-tests.el --- The Secret Service's items as a tree  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'secrets-view)

(defconst secrets-view-tests--password "hunter2-the-fake"
  "The only password there is.")

(defmacro secrets-view-tests--with-view (&rest body)
  "Evaluate BODY in a view of a fake service; `asked' counts passwords read."
  (declare (debug t))
  `(let ((asked 0) (secrets-enabled t))
     (cl-letf (((symbol-function 'secrets-list-collections) (lambda () '("Login" "Empty")))
               ((symbol-function 'secrets-list-items) (lambda (coll) (and (equal coll "Login") '("mail" "web"))))
               ((symbol-function 'secrets-get-attributes) (lambda (_ item) `((:user . "joe") (:service . ,item))))
               ((symbol-function 'secrets-get-secret)
                (lambda (&rest _) (cl-incf asked) (copy-sequence secrets-view-tests--password))))
       (save-window-excursion
         (secrets-show-secrets)
         (unwind-protect (with-current-buffer "*Secrets*" ,@body) (kill-buffer "*Secrets*"))))))

(defun secrets-view-tests--key (key)
  "Run what KEY runs here, as the command loop does."
  (setq last-nonmenu-event nil)
  (call-interactively (key-binding (kbd key)))
  (run-hooks 'post-command-hook))

(defun secrets-view-tests--holds-p ()
  "Whether the password is in the text, properties, overlays or undo."
  (string-search secrets-view-tests--password
                 (let ((print-circle t))
                   (prin1-to-string (list (buffer-string) buffer-undo-list
                                          (mapcar #'overlay-properties (overlays-in (point-min) (point-max))))))))

(ert-deftest secrets-view-opens-an-item-without-reading-its-password ()
  (secrets-view-tests--with-view
   (secrets-view-tests--key "TAB")
   (secrets-view-tests--key "n")
   (secrets-view-tests--key "RET")
   (should (string-match-p "^      user +joe\n      service +mail\n" (buffer-string)))
   (should (string-match-p "^      password +•" (buffer-string)))
   (secrets-view-tests--key "<backtab>")
   (secrets-view-tests--key "<backtab>")
   (should (= asked 0))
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
