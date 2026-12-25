;;; romacs-agent-complete-paths-tests.el --- Composer references  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'romacs-agent-complete)
(require 'romacs-agent-complete-paths)
(require 'romacs-agent-log-source)
(require 'project)

(ert-deftest romacs-agent-complete-paths-project ()
  (let* ((dir (make-temp-file "agent-index" t))
         (default-directory (file-name-as-directory dir)))
    (unwind-protect
        (progn
          (should (zerop (call-process "git" nil nil nil "init" "-q")))
          (make-directory "src")
          (write-region "x" nil "src/needle.el" nil 'silent)
          (should (zerop (call-process "git" nil nil nil "add" "src/needle.el")))
          (let ((paths (cdr (romacs-agent-complete-paths--index default-directory))))
            (should (member "src/needle.el" paths))
            (should (member "src/" paths))))
      (delete-directory dir t))))

(defun romacs-agent-complete-paths-tests--state (&rest files)
  (let ((state (romacs-agent-complete-state-create)))
    (setf (romacs-agent-complete-state-paths state)
          (make-romacs-agent-complete--cache :key '("/tmp/" . project)
                                             :expiry (+ 60 (float-time)) :rows files))
    state))

(ert-deftest romacs-agent-complete-paths-live ()
  (let ((source (generate-new-buffer "paths-live.el"))
        (session (romacs-agent--make :cwd "/tmp/"))
        (state (romacs-agent-complete-paths-tests--state "paths-live.el" "src/" "src/other.el")))
    (unwind-protect
        (with-temp-buffer
          (with-current-buffer source
            (setq buffer-file-name "/tmp/paths-live.el")
            (insert "draft"))
          (should (equal (romacs-agent-complete-discover session ?@ "sothel:2-5" state)
                         '(("@src/other.el:2-5" "file"))))
          (let ((rows (romacs-agent-complete-discover session ?@ "PATHS-LIVE:1" state)))
            (should (equal (mapcar #'car rows) '("@paths-live.el:1")))
            (let ((resolve (nth 2 (car rows))))
              (should (equal (funcall resolve) "Romacs buffer \"paths-live.el\":1"))
              (setf (romacs-agent-complete-state-exclude state) (list source))
              (should (equal (romacs-agent-complete-discover session ?@ "paths-live" state)
                             '(("@paths-live.el" "file"))))
              (with-current-buffer source (rename-buffer "renamed-live.el" t))
              (should-error (funcall resolve) :type 'user-error))))
      (kill-buffer source))))

(ert-deftest romacs-agent-complete-paths-outside-from-home ()
  ;; An open file outside the project is `~/...', and typed in full by
  ;; either name it comes before a longer one.
  (let* ((session (romacs-agent--make :cwd "/usr/"))
         (state (romacs-agent-complete-paths-tests--state "src/"))
         (file (expand-file-name "~/elsewhere/outside.el"))
         (buffers (mapcar (lambda (name)
                            (with-current-buffer (generate-new-buffer "outside")
                              (setq buffer-file-name name)
                              (current-buffer)))
                          (list (concat file ".bak") file))))
    ;; The tests' home can be in /tmp.
    (setf (romacs-agent-complete--key (romacs-agent-complete-state-paths state)) '("/usr/" . project))
    (unwind-protect
        (cl-letf (((symbol-function 'buffer-list) (lambda (&rest _) buffers)))
          (dolist (query (list "~/elsewhere/outside.el" file))
            (should (equal (romacs-agent-complete-query session ?@ query state nil)
                           '(("@~/elsewhere/outside.el" "open file")
                             ("@~/elsewhere/outside.el.bak" "open file"))))))
      (dolist (buffer buffers)
        (with-current-buffer buffer (setq buffer-file-name nil))
        (kill-buffer buffer)))))

(ert-deftest romacs-agent-complete-paths-region ()
  (let ((source (generate-new-buffer "selected-file"))
        (session (romacs-agent--make :cwd "/tmp/"))
        (state (romacs-agent-complete-paths-tests--state "paths-live.el" "src/" "src/other.el")))
    (unwind-protect
        (with-temp-buffer
          (with-current-buffer source
            (insert "excerpt")
            (setq-local transient-mark-mode t)
            (push-mark 1 t t))
          (let ((action (nth 2 (assoc "@region" (romacs-agent-complete-discover session ?@ "region" state)))))
            (should (string-match-p "selected-file.*characters 1 to 8" (funcall action)))
            (with-current-buffer source (insert "changed"))
            (should-error (funcall action) :type 'user-error)))
      (kill-buffer source))))

(ert-deftest romacs-agent-complete-paths-continue-directory ()
  (with-temp-buffer
    (setq-local romacs-agent-log--session (romacs-agent--make :cwd "/tmp/"))
    (let ((chat (current-buffer)))
      (dolist (tail '("" " next"))
        (with-temp-buffer
          (setq-local romacs-agent-composer--chat chat
                      romacs-agent-complete--state
                      (romacs-agent-complete-paths-tests--state "notes/" "notes/todo.org"))
          (insert "@not" tail)
          (backward-char (length tail))
          (romacs-agent-complete-accept (car (romacs-agent-complete-candidates)))
          (should (equal (caar (romacs-agent-complete-candidates)) "@notes/todo.org"))
          (insert "to")
          (should (equal (buffer-string) (concat "@notes/to" tail)))
          (romacs-agent-complete-accept (car (romacs-agent-complete-candidates)))
          (should (equal (buffer-string) (concat "@notes/todo.org " (string-trim-left tail)))))))))

(ert-deftest romacs-agent-complete-paths-expiry ()
  (let ((state (romacs-agent-complete-paths-tests--state "seen.el"))
        callbacks cancelled)
    (setf (romacs-agent-complete--expiry (romacs-agent-complete-state-paths state)) 0)
    (cl-letf (((symbol-function 'isolate-spawn) (lambda (_ dir &rest _) dir))
              ((symbol-function 'isolate-future-cancel) (lambda (future)
                 (push future cancelled)
                 (funcall (car callbacks) future)))
              ((symbol-function 'isolate-on-done) (lambda (future done) (push done callbacks) future))
              ((symbol-function 'isolate-await) (lambda (done)
                 (when (member done cancelled) (signal 'quit nil))
                 (cons 'project (list done)))))
      (should (equal (romacs-agent-complete--files state "/tmp/" nil) '("seen.el")))
      (should (equal (romacs-agent-complete--files state "/tmp/" nil) '("seen.el")))
      (should-not (romacs-agent-complete--files state "/elsewhere/" nil))
      (should (= 2 (length callbacks)))
      (should (equal cancelled '("/tmp/")))
      (funcall (cadr callbacks) "late")
      (should (romacs-agent-complete-pending-p state ?@))
      (funcall (car callbacks) "fresh")
      (should (equal (romacs-agent-complete--files state "/elsewhere/" "src/") '("fresh")))
      (romacs-agent-complete--files state "/third/" nil)
      (romacs-agent-complete-dispose state)
      (should (equal cancelled '("/third/" "/tmp/")))
      (funcall (car callbacks) "disposed")
      (should-not (romacs-agent-complete-state-paths state)))))

(ert-deftest romacs-agent-complete-paths-drops-an-older-listing-uncopied ()
  "Typing `/' while an older listing waits cancels it, which delivers what
its worker sent already.  No key pays for a copy of rows nobody will see."
  (let ((state (romacs-agent-complete-state-create)) callback
        (reply (record 'isolate-future nil 0 'done
                       (freeze (cons 'project (mapcar #'number-to-string (number-sequence 1 10000)))) nil nil nil)))
    (cl-letf (((symbol-function 'isolate-spawn) (lambda (&rest _) reply))
              ((symbol-function 'isolate-on-done) (lambda (future done) (setq callback done) future))
              ((symbol-function 'isolate-future-cancel) (lambda (future) (funcall callback future))))
      (romacs-agent-complete--files state "/tmp/" nil)
      (let ((before (car (memory-use-counts))))
        (should-not (romacs-agent-complete--files state "/elsewhere/" "src/"))
        (should (< (- (car (memory-use-counts)) before) 1000)))
      (should (romacs-agent-complete-pending-p state ?@)))))

(ert-deftest romacs-agent-complete-paths-subdirectory ()
  (let* ((dir (file-name-as-directory (make-temp-file "agent-folder" t)))
         (default-directory dir))
    (unwind-protect
        (progn
          (make-directory "notes")
          (write-region "x" nil "todo.org" nil 'silent)
          (should (member "todo.org" (cdr (romacs-agent-complete-paths--index dir))))
          (write-region "x" nil "notes/todo.org" nil 'silent)
          (should (member "notes/todo.org" (cdr (romacs-agent-complete-paths--index dir "notes/")))))
      (delete-directory dir t))))

(ert-deftest romacs-agent-complete-paths-keep-exact ()
  (let ((paths (append (mapcar (lambda (n) (format "a%d/pkg/index.ts" n)) (number-sequence 1 80))
                       '("pkg/index.ts"))))
    (should (equal "pkg/index.ts" (car (romacs-agent-complete-paths--top "pkg/index.ts" paths)))))
  (let ((state (romacs-agent-complete-paths-tests--state "region")))
    (should (assoc "@./region" (romacs-agent-complete-discover (romacs-agent--make :cwd "/tmp/") ?@ "region" state)))))


(ert-deftest romacs-agent-complete-paths-narrows-to-the-same-matches ()
  "Each key searches the last one's matches, and finds what a whole search does."
  (let ((files (append (mapcar (lambda (n) (format "src/layout-%d.rs" n)) (number-sequence 1 50))
                       (mapcar (lambda (n) (format "doc/notes %d/README.org" n)) (number-sequence 1 50))))
        (romacs-agent-complete-paths--last nil)
        (searched nil))
    (cl-letf* ((literal (symbol-function 'romacs-agent-complete-paths--literal))
               ((symbol-function 'romacs-agent-complete-paths--literal)
                (lambda (query table) (setq searched (length table)) (funcall literal query table))))
      (dolist (query '("s" "sl" "slt" "sl" "l" "la" "LAY" "lay" "layout-1" "layout-12" "layout-12x" "no" "notes 4" "" "d"))
        (should (equal (romacs-agent-complete-paths--narrow query files)
                       (romacs-agent-complete-paths--matches query files))))
      (romacs-agent-complete-paths--narrow "layout-1" files)
      (romacs-agent-complete-paths--narrow "layout-12" files)
      (should (= searched 11))
      ;; So are abbreviations, from the abbreviations before them.
      (romacs-agent-complete-paths--narrow "lyt1" files)
      (should (equal (romacs-agent-complete-paths--narrow "lyt12" files) '("src/layout-12.rs")))
      ;; Another index is searched whole.
      (should (equal (romacs-agent-complete-paths--narrow "layout-123" (list "layout-1234")) '("layout-1234"))))))

;;; romacs-agent-complete-paths-tests.el ends here
