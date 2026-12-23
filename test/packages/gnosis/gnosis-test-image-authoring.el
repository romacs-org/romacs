;;; gnosis-test-image-authoring.el --- Media attachment regressions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Code:
(require 'ert)
(require 'gnosis-image-test-support)
(require 'gnosis-model-test-support)

(defmacro gnosis-test-image-authoring-with-db (&rest body)
  "Run BODY with owned media fixture storage."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let ((temporary-file-directory (expand-file-name "tmp/" gnosis-dir)))
       (make-directory temporary-file-directory)
       ,@body)))

(defconst gnosis-test-image-authoring-black
  (base64-decode-string "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAGCAIAAABxZ0isAAAADElEQVR4nGNgGIwAAACWAAGzNRKNAAAAAElFTkSuQmCC"))

(defun gnosis-test-image-authoring-write-black (file)
  (let ((coding-system-for-write 'no-conversion))
    (write-region gnosis-test-image-authoring-black nil file nil 'silent)))

(defun gnosis-test-image-authoring-key (key command)
  (should (eq (key-binding (kbd key)) command))
  (execute-kbd-macro (kbd key)))

(defun gnosis-test-image-authoring-evidence ()
  (mapcar (lambda (table)
            (cons table (sqlite-select gnosis-db (format "SELECT * FROM %s ORDER BY 1" table))))
          '(scheduler_baseline scheduler_state review_events review_voids
            practice_events practice_voids study_session study_history)))

(defun gnosis-test-image-authoring-all-rows ()
  (cons (mapcar (lambda (table)
                 (sqlite-select gnosis-db (format "SELECT * FROM %s ORDER BY 1" table)))
               '(themata extras thema_tag thema_links))
        (gnosis-test-image-authoring-evidence)))

(defun gnosis-test-image-authoring-seed (reference &optional type)
  (gnosis-add-thema-fields (or type "image-occlusion") "Question"
                          (if (equal type "image-region") (list reference) (list reference "left" "hide-all"))
                          (if (equal type "image-region") '("left") '("Authored answer"))
                          "Explanation" '("test") 0 nil nil 12345
                          (unless (equal type "image-region") '("Alias")))
  (gnosis-scheduler-accept-review (make-string 64 ?a) 12345 'success 1000000 (gnosis--today-int))
  (sqlite-execute gnosis-db
                  "INSERT INTO practice_events VALUES ('practice', 12345, 'session', 1, 1000000, 3)")
  (should (= 1 (length (gnosis-select '* 'review-events))))
  (should (= 1 (length (gnosis-select '* 'practice-events)))))

(defun gnosis-test-image-authoring-resources ()
  (let ((root (gnosis-assets-root)))
    (and (file-directory-p root) (directory-files root nil "^[^.].*"))))

(defun gnosis-test-image-authoring-stages ()
  (let ((root (gnosis-assets-root)))
    (append (and (file-directory-p root) (directory-files root nil "^\\.import-"))
            (directory-files temporary-file-directory nil "^gnosis-image-\\(source\\|edit\\)-"))))

(defun gnosis-test-image-authoring-kill-drafts ()
  (dolist (name '("*Gnosis NEW*" "*Gnosis Edit*"))
    (when-let* ((buffer (get-buffer name)))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer))))

(defmacro gnosis-test-image-authoring-prompts (&rest body)
  `(cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
             ((symbol-function 'gnosis-image-edit-regions)
              (lambda (scene) (copy-tree (alist-get 'regions scene))))
             ((symbol-function 'completing-read)
              (lambda (_ choices &optional _predicate _require _initial _history default &rest _)
                (or default (caar choices)))))
     ,@body))

;; An 8 by 6 grayscale JPEG.
(defconst gnosis-test-image-authoring-jpeg
  (base64-decode-string "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAAGAAgBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAB//EABsQAAAHAQAAAAAAAAAAAAAAAAABBQcZU5PS/9oACAEBAAA/ACmWx0K1HUuh/9k="))

(ert-deftest gnosis-test-image-authoring-u1-public-source-filenames ()
  (dolist (name '("simple.png" "image.json" "Ανατομία εικόνα [αριστερά].png" "Εικόνα [gray].jpg"))
    (gnosis-test-image-authoring-with-db
      (save-window-excursion
        (let* ((png (gnosis-test-image--file))
               (file (expand-file-name name gnosis-dir)) (gnosis-save-hook nil) source)
          (if (string-suffix-p ".jpg" name)
              (let ((coding-system-for-write 'no-conversion))
                (write-region gnosis-test-image-authoring-jpeg nil file nil 'silent))
            (copy-file png file))
          (setq source (with-temp-buffer (set-buffer-multibyte nil)
                                         (insert-file-contents-literally file)
                                         (secure-hash 'sha256 (current-buffer))))
          (unwind-protect
              (progn
                (gnosis-add-thema "basic" "Question" "Hint" "Answer" "Explanation")
                (goto-char (point-min)) (search-forward "Question")
                (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) file))
                          ((symbol-function 'read-string)
                           (lambda (prompt &rest _)
                             (if (string-prefix-p "Source" prompt) "Πηγή" "CC0 [notice]"))))
                  (gnosis-test-image-authoring-key "C-c C-a" 'gnosis-image-attach))
                (gnosis-test-image-authoring-key "C-c C-c" 'gnosis-save)
                (let ((id (car (gnosis-select 'id 'themata nil t))))
                  (gnosis-sqlite-close gnosis-db)
                  (setq gnosis-db (gnosis-db--open gnosis-dir))
                  (gnosis-edit-thema id)
                  (let ((scene (gnosis-image-resolve (car (gnosis-image-references (buffer-string))))))
                    (should (equal source (gnosis-assets-hash (alist-get 'path scene))))
                    (should (equal "Πηγή" (alist-get 'source scene)))
                    (should (equal "CC0 [notice]" (alist-get 'attribution scene)))))
                (should-not (gnosis-test-image-authoring-stages)))
            (gnosis-test-image-authoring-kill-drafts)))))))

(ert-deftest gnosis-test-image-authoring-copy-faults-leave-no-stage-and-retry ()
  ;; A simple name is staged beside the assets; any other in a temporary directory.
  (dolist (name '("plain.png" "Ανατομία [left].png"))
    (gnosis-test-image-authoring-with-db
      (let* ((original (gnosis-test-image--file))
             (file (expand-file-name name gnosis-dir))
             (copy (symbol-function 'copy-file)))
        (copy-file original file)
        (dolist (fault '(drift error quit))
          (cl-letf (((symbol-function 'copy-file)
                     (lambda (src dst &rest args)
                       (cond ((not (equal src file)) (apply copy src dst args))
                             ((eq fault 'drift)
                              (unwind-protect
                                  (progn (gnosis-test-image-authoring-write-black file)
                                         (apply copy src dst args))
                                (funcall copy original file t)))
                             (t (signal fault '("Copy interrupted")))))))
            (should (equal (list name fault (if (eq fault 'drift) 'user-error fault))
                           (list name fault (condition-case err (progn (gnosis-image-import file) nil)
                                              ((error quit) (car err)))))))
          (should-not (gnosis-test-image-authoring-stages)))
        (let ((reference (gnosis-image-import file)))
          (should (equal reference (gnosis-image-import file)))
          (should (equal (gnosis-assets-hash original)
                         (gnosis-assets-hash (alist-get 'path (gnosis-image-resolve reference))))))))))

(ert-deftest gnosis-test-image-authoring-managed-confinement-controls ()
  (gnosis-test-image-authoring-with-db
    (dolist (name '("../escape.png" "/tmp/escape.png" "sub/file.png" "." ".." "x[1].png" "x y.png"))
      (should-error (gnosis-assets--name name) :type 'user-error))
    (let* ((source (gnosis-test-image--file)) (link (expand-file-name "linked.png" gnosis-dir)))
      (make-symbolic-link source link)
      (should-error (gnosis-image-import link) :type 'user-error))))

(ert-deftest gnosis-image-reattach-cancel-and-revision-preserve-draft ()
  (gnosis-test-with-db
   (save-window-excursion
     (let* ((file (gnosis-test-image--file))
            (old (gnosis-image-import file gnosis-test-image--regions))
            (revised (gnosis-image-import file (cdr gnosis-test-image--regions))))
       (unwind-protect
           (progn
             (gnosis-add-thema "image-region" "My question" old "left" "My explanation" '("my_tag"))
             (let ((before (buffer-string)))
               (cl-letf (((symbol-function 'gnosis-image--read-fields)
                          (lambda (&rest _) (signal 'quit nil))))
                 (should (eq 'quit (condition-case err (gnosis-image-attach) (quit (car err))))))
               (should (equal-including-properties before (buffer-string))))
             (cl-letf (((symbol-function 'gnosis-image--read-fields)
                        (lambda (reference &optional _occlusion)
                                                  (should (equal reference old))
                          (list (list revised) '("right")))))
               (execute-kbd-macro (kbd "C-c C-a")))
             (let ((row (car (gnosis-export-parse-themata))))
               (should (equal "My question" (nth 2 row)))
               (should (equal (list revised) (nth 3 row)))
               (should (equal '("right") (nth 4 row)))
               (should (equal "My explanation" (nth 5 row)))
               (should (equal '("my_tag") (nth 6 row))))
             (should (gnosis-image-resolve old "left"))
             (let ((owner (current-buffer)))
               (cl-letf (((symbol-function 'gnosis-image--read-fields)
                          (lambda (&rest _)
                            (with-current-buffer owner (goto-char (point-max)) (insert "User typing"))
                            (list (list old) '("left")))))
                 (should-error (gnosis-image-attach)))
               (should (string-suffix-p "User typing" (buffer-string)))
               (should (equal (list revised) (nth 3 (car (gnosis-export-parse-themata)))))))
         (when (get-buffer "*Gnosis NEW*") (kill-buffer "*Gnosis NEW*")))))))

(ert-deftest gnosis-image-targets-reattach-real-codec-aliases-policy ()
  (gnosis-test-with-db
   (let* ((reference (gnosis-image-import (gnosis-test-image--file)
                                         gnosis-test-image-targets--regions)))
     (with-temp-buffer
       (org-mode)
       (gnosis-export--insert-thema "NEW" "image-occlusion" "Question"
                                    (concat reference "\n- artery\n- hide-all")
                                    "Authored answer" "Explanation" '("tag") nil '("Arteria"))
       (setq major-mode 'gnosis-edit-mode)
       (goto-char (point-min))
       (cl-letf (((symbol-function 'gnosis-image--read-resource) (lambda (&rest _) reference))
                 ;; RET on every other prompt: the card's own policy must be offered.
                 ((symbol-function 'completing-read)
                  (lambda (prompt _choices &optional _predicate _require _initial _history default &rest _)
                    (if (string-prefix-p "Expected" prompt) "2: Vein" default)))
                 ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
         (gnosis-image-attach))
       (let ((row (car (gnosis-export-parse-themata))))
         (should (equal (nth 3 row) (list reference "vein" "hide-all")))
         (should (equal (nth 4 row) '("Authored answer")))
         (should (equal (nth 8 row) '("Arteria"))))))))

(ert-deftest gnosis-image-region-edit-resource-drift-preserves-draft ()
  (dolist (mutation '(raster manifest))
    (gnosis-test-with-db
     (save-window-excursion
       (let* ((file (gnosis-test-image--file))
              (reference (gnosis-image-import file gnosis-test-image--regions)))
         (unwind-protect
             (progn
               (gnosis-add-thema "image-region" "Question" reference "left" "Explanation")
               (let ((before (buffer-string))
                     (inventory (directory-files (gnosis-assets-root) nil "^[^.]"))
                     (rows (gnosis-select '* 'themata)))
                 (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                           ((symbol-function 'completing-read)
                            (lambda (_ choices &rest _) (caar choices)))
                           ((symbol-function 'read-string) (lambda (&rest _) ""))
                           ((symbol-function 'gnosis-image-edit-regions)
                            (lambda (scene)
                              (if (eq mutation 'raster)
                                  (let ((coding-system-for-write 'no-conversion))
                                    (write-region
                                     (base64-decode-string
                                      "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAGCAIAAABxZ0isAAAADElEQVR4nGNgGIwAAACWAAGzNRKNAAAAAElFTkSuQmCC")
                                     nil (alist-get 'path scene) nil 'silent))
                                ;; Valid JSON, semantically identical, different bytes.
                                (write-region " " nil
                                              (expand-file-name "image.json" (alist-get 'directory scene))
                                              t 'silent))
                              (cdr (copy-tree gnosis-test-image--regions)))))
                   (should-error (call-interactively (key-binding (kbd "C-c C-a")))
                                 :type 'user-error))
                 (should (equal-including-properties before (buffer-string)))
                 (should (equal rows (gnosis-select '* 'themata)))
                 (should (equal inventory (directory-files (gnosis-assets-root) nil "^[^.]")))
                 (should (equal (list reference) (nth 3 (car (gnosis-export-parse-themata)))))))
           (when (get-buffer "*Gnosis NEW*") (kill-buffer "*Gnosis NEW*"))))))))

(ert-deftest gnosis-test-image-authoring-prompt-drift-refused ()
  (pcase-dolist (`(,type ,boundary ,mutation) '(("image-region" "Reuse" raster)
                                                ("image-occlusion" "Source" raster)
                                                ("image-occlusion" "Attribution" manifest)))
      (gnosis-test-image-authoring-with-db
        (save-window-excursion
          (let* ((original (gnosis-test-image--file))
                 (reference (gnosis-image-import original gnosis-test-image--regions))
                 (scene (gnosis-image-resolve reference))
                 (path (alist-get 'path scene))
                 (manifest (expand-file-name "image.json" (alist-get 'directory scene)))
                 (gnosis-save-hook nil) changed)
            (unwind-protect
                (progn
                  (gnosis-test-image-authoring-seed reference type)
                  (gnosis-edit-thema 12345)
                  ;; Settle lazy redisplay properties before the exact snapshot.
                  (font-lock-ensure)
                  (let ((before (buffer-string)) (rows (gnosis-test-image-authoring-all-rows))
                        (resources (gnosis-test-image-authoring-resources))
                        (mutate (lambda (prompt)
                                  (when (and (not changed) (string-prefix-p boundary prompt))
                                    (setq changed t)
                                    (if (eq mutation 'raster)
                                        (gnosis-test-image-authoring-write-black path)
                                      (write-region " " nil manifest t 'silent))))))
                    (gnosis-test-image-authoring-prompts
                     (cl-letf (((symbol-function 'y-or-n-p)
                                (lambda (prompt) (funcall mutate prompt) t))
                               ((symbol-function 'read-string)
                                (lambda (prompt initial &rest _)
                                  (funcall mutate prompt) initial)))
                       (should-error (gnosis-test-image-authoring-key "C-c C-a" 'gnosis-image-attach))))
                    (should changed)
                    (should (equal-including-properties before (buffer-string)))
                    (should (equal rows (gnosis-test-image-authoring-all-rows)))
                    (should (equal resources (gnosis-test-image-authoring-resources)))
                    (should-not (gnosis-test-image-authoring-stages))))
              (gnosis-test-image-authoring-kill-drafts)))))))

(ert-deftest gnosis-test-image-authoring-b1-same-owner-positive ()
  (gnosis-test-image-authoring-with-db
    (save-window-excursion
      (let* ((original (gnosis-test-image--file))
             (reference (gnosis-image-import original gnosis-test-image--regions "Original source" "Author"))
             (scene (gnosis-image-resolve reference))
             (raster-hash (gnosis-assets-hash (alist-get 'path scene)))
             (manifest-hash (gnosis-assets-hash (expand-file-name "image.json" (alist-get 'directory scene))))
             (gnosis-save-hook nil))
        (unwind-protect
            (progn
              (gnosis-test-image-authoring-seed reference)
              (let ((evidence (gnosis-test-image-authoring-evidence)))
                (gnosis-edit-thema 12345)
                (let ((before (car (gnosis-export-parse-themata))))
                  (gnosis-test-image-authoring-prompts
                   (cl-letf (((symbol-function 'read-string)
                              (lambda (prompt initial &rest _)
                                (if (string-prefix-p "Source" prompt) "Updated source" initial))))
                     (gnosis-test-image-authoring-key "C-c C-a" 'gnosis-image-attach)))
                  (let* ((after (car (gnosis-export-parse-themata)))
                         (new-reference (car (nth 3 after)))
                         (new-scene (gnosis-image-resolve new-reference)))
                    (should-not (equal reference new-reference))
                    (should (equal "Updated source" (alist-get 'source new-scene)))
                    (should (equal "Author" (alist-get 'attribution new-scene)))
                    (should (equal raster-hash (gnosis-assets-hash (alist-get 'path new-scene))))
                    (dolist (index '(0 1 2 4 5 6 8)) (should (equal (nth index before) (nth index after))))
                    (gnosis-test-image-authoring-key "C-c C-c" 'gnosis-save)
                    (gnosis-sqlite-close gnosis-db)
                    (setq gnosis-db (gnosis-db--open gnosis-dir))
                    (gnosis-edit-thema 12345)
                    (should (equal new-reference (car (nth 3 (car (gnosis-export-parse-themata))))))
                    (should (equal evidence (gnosis-test-image-authoring-evidence)))
                    (should (equal raster-hash (gnosis-assets-hash (alist-get 'path scene))))
                    (should (equal manifest-hash (gnosis-assets-hash (expand-file-name "image.json" (alist-get 'directory scene)))))
                    (should (gnosis-image-resolve reference))))))
          (gnosis-test-image-authoring-kill-drafts))))))

(ert-deftest gnosis-test-image-authoring-b1-exact-copy-drift-refused ()
  "Keep the existing exact-raster-copy defense in both publication phases."
  (dolist (kind '(raster manifest))
   (dolist (phase '(1 2))
    (gnosis-test-image-authoring-with-db
      (save-window-excursion
        (let* ((original (gnosis-test-image--file))
               (reference (gnosis-image-import original gnosis-test-image--regions "Original source" "Author"))
               (scene (gnosis-image-resolve reference))
               (path (if (eq kind 'raster) (alist-get 'path scene)
                       (expand-file-name "image.json" (alist-get 'directory scene))))
               (bytes (with-temp-buffer (set-buffer-multibyte nil)
                                        (insert-file-contents-literally path) (buffer-string)))
               (original-hash (gnosis-assets-hash path))
               (copy (symbol-function 'copy-file))
               (gnosis-save-hook nil) (copies 0) injected)
          (unwind-protect
              (progn
                (gnosis-test-image-authoring-seed reference)
                (let ((rows (gnosis-test-image-authoring-all-rows)) (resources (gnosis-test-image-authoring-resources)))
                  (gnosis-edit-thema 12345)
                  (let ((before (buffer-string)))
                    (gnosis-test-image-authoring-prompts
                     (cl-letf (((symbol-function 'read-string) (lambda (_ initial &rest _) initial))
                               ((symbol-function 'copy-file)
                                (lambda (src dst &rest args)
                                  (when (equal src path) (cl-incf copies))
                                  (if (and (equal src path) (= copies phase))
                                      (unwind-protect
                                          (progn
                                            (setq injected t)
                                            (if (eq kind 'raster) (gnosis-test-image-authoring-write-black path)
                                              (write-region " " nil path t 'silent))
                                            (apply copy src dst args))
                                        (let ((coding-system-for-write 'no-conversion))
                                          (write-region bytes nil path nil 'silent)))
                                    (apply copy src dst args)))))
                       (should-error (gnosis-test-image-authoring-key "C-c C-a" 'gnosis-image-attach) :type 'user-error)))
                    (should injected)
                    (should (equal before (buffer-string)))
                    (should (equal rows (gnosis-test-image-authoring-all-rows)))
                    (should (equal resources (gnosis-test-image-authoring-resources)))
                    (should-not (gnosis-test-image-authoring-stages))
                    (should (equal original-hash (gnosis-assets-hash path)))
                    (should (gnosis-image-resolve reference))
                    ;; Retry after restoration takes the ordinary path.
                    (gnosis-test-image-authoring-prompts
                     (cl-letf (((symbol-function 'read-string) (lambda (_ initial &rest _) initial)))
                       (gnosis-test-image-authoring-key "C-c C-a" 'gnosis-image-attach)))
                    (should (equal reference (car (nth 3 (car (gnosis-export-parse-themata))))))
                    (should (equal rows (gnosis-test-image-authoring-all-rows))))))
            (gnosis-test-image-authoring-kill-drafts))))))))

(ert-deftest gnosis-test-image-authoring-b1-quit-preserves-owned-state ()
  (dolist (boundary '(prompt copy))
    (gnosis-test-image-authoring-with-db
      (save-window-excursion
        (let* ((original (gnosis-test-image--file))
               (reference (gnosis-image-import original gnosis-test-image--regions "Original source" "Author"))
               (scene (gnosis-image-resolve reference))
               (raster-hash (gnosis-assets-hash (alist-get 'path scene)))
               (copy (symbol-function 'copy-file))
               (gnosis-save-hook nil) reached)
          (unwind-protect
              (progn
                (gnosis-test-image-authoring-seed reference)
                (let ((rows (gnosis-test-image-authoring-all-rows)) (resources (gnosis-test-image-authoring-resources)))
                  (gnosis-edit-thema 12345)
                  (let ((draft (buffer-string)))
                    (gnosis-test-image-authoring-prompts
                     (cl-letf (((symbol-function 'read-string)
                                (lambda (_ initial &rest _)
                                  (when (eq boundary 'prompt)
                                    (setq reached t) (signal 'quit nil))
                                  initial))
                               ((symbol-function 'copy-file)
                                (lambda (&rest args)
                                  (if (eq boundary 'copy)
                                      (progn (setq reached t) (signal 'quit nil))
                                    (apply copy args)))))
                       (should (eq 'quit (condition-case nil
                                             (gnosis-test-image-authoring-key "C-c C-a" 'gnosis-image-attach)
                                           (quit 'quit))))))
                    (should reached)
                    (should (equal draft (buffer-string)))
                    (should (equal rows (gnosis-test-image-authoring-all-rows)))
                    (should (equal resources (gnosis-test-image-authoring-resources)))
                    (should-not (gnosis-test-image-authoring-stages))
                    (should (equal raster-hash (gnosis-assets-hash (alist-get 'path scene))))
                    (should (gnosis-image-resolve reference)))))
            (gnosis-test-image-authoring-kill-drafts)))))))

(provide 'gnosis-test-image-authoring)
;;; gnosis-test-image-authoring.el ends here
