;;; gnosis-test-model-targets.el --- Surface targets -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Deterministic geometry, revision and ownership contracts.
;;; Code:
(require 'ert)
(require 'gnosis-model)
(require 'gnosis-model-test-support)
(require 'gnosis-export-import)

(ert-deftest gnosis-model-targets-invalid-manifests-refused ()
  (gnosis-test-with-db
   (let* ((file (gnosis-test-model-targets--fixture))
          (original (gnosis-model--scene file))
          (dir (file-name-directory file)))
     (dolist (change '((version . 3) (targets . nil)))
       (let ((scene (copy-tree original)))
         (setf (alist-get (car change) scene) (cdr change))
         (should-error (gnosis-model--validate-targets scene dir))))
     (dolist (change '((face . 2) (barycentric . (0 0 0)) (tolerance . 0) (kind . "unknown") (mesh . "absent")))
       (let ((scene (copy-tree original)))
         (setf (alist-get (car change) (nth 1 (alist-get 'targets scene))) (cdr change))
         (should-error (gnosis-model--validate-targets scene dir)))))))

(ert-deftest gnosis-model-targets-author-id-and-barycentric ()
  (let ((context (list :used-ids '("landmark-1" "landmark-3"))))
    (should (equal "landmark-2" (gnosis-model--author-id context)))
    (should (equal "landmark-4" (gnosis-model--author-id context))))
  (let ((bary (gnosis-model--barycentric '(8 4 0) '((0 0 0) (10 0 0) (10 10 0)))))
    (should (< (abs (- (nth 0 bary) 0.2)) 0.000001))
    (should (< (abs (- (nth 1 bary) 0.4)) 0.000001))))

(ert-deftest gnosis-model-targets-native-edit-cancel-and-retained-ids ()
  (with-temp-buffer
    (setq-local canvas-3d--question-target nil)
    (gnosis-test-with-db
     (let* ((file (gnosis-test-model-targets--fixture))
            (scene (gnosis-model--scene file))
            (original (copy-tree scene))
            (context (list :scene scene :directory (file-name-directory file) :target "tip"))
            (gnosis-model--author-context context)
            (canvas-3d--question-target nil)
            (canvas-3d-selected-id nil))
       (cl-letf (((symbol-function 'gnosis-model--author-check) #'ignore)
                 ((symbol-function 'canvas-3d--request) #'ignore)
                 ((symbol-function 'read-string) (lambda (&rest _) "Changed"))
                 ((symbol-function 'read-number) (lambda (&rest _) 2)))
         (gnosis-model-author-edit)
         (should (equal scene original))
         (should (equal "tip" (plist-get context :target)))
         (should (= 2 (alist-get 'tolerance (gnosis-model-target (plist-get context :scene) "tip"))))
         (let ((before (copy-tree (plist-get context :scene))))
           (cl-letf (((symbol-function 'read-number) (lambda (&rest _) (signal 'quit nil))))
             (should (eq 'cancelled (condition-case nil (gnosis-model-author-edit) (quit 'cancelled)))))
           (should (equal before (plist-get context :scene))))
         (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
           (gnosis-model-author-remove))
         (should-error (gnosis-model-target (plist-get context :scene) "tip"))
         (should (equal original (gnosis-model--scene file))))))))

;; Yes to removing such a target changed nothing: the mesh's own came straight back.
(ert-deftest gnosis-model-targets-refuse-to-remove-what-comes-back ()
  (with-temp-buffer
    (gnosis-test-with-db
     (let* ((file (gnosis-test-model-targets--fixture))
            (scene (gnosis-model--scene file))
            (authored (alist-get 'targets scene))
            (asked 0))
       (cl-letf (((symbol-function 'gnosis-model--author-check) #'ignore)
                 ((symbol-function 'canvas-3d--request) #'ignore)
                 ((symbol-function 'yes-or-no-p) (lambda (&rest _) (cl-incf asked) t)))
         (pcase-dolist (`(,version ,targets ,id ,removed)
                        `((2 ,(cdr authored) "mesh" nil)
                          (1 nil "mesh" nil)
                          (2 ,authored "whole" t)
                          ;; Another whole target covers the mesh, so this one does go.
                          (2 ,(cons (gnosis-model--object-target (car (alist-get 'objects scene))) authored) "mesh" t)))
           (let* ((draft (append `((version . ,version) (targets . ,targets)) (copy-tree scene)))
                  (gnosis-model--author-context (list :scene draft :directory (file-name-directory file) :target id)))
             (setq asked 0)
             (if removed (gnosis-model-author-remove)
               (should-error (gnosis-model-author-remove) :type 'user-error))
             (should (= asked (if removed 1 0)))
             (should (eq removed (not (seq-find (lambda (target) (equal id (alist-get 'id target)))
                                                (gnosis-model--targets (plist-get gnosis-model--author-context :scene)))))))))))))

(ert-deftest gnosis-model-targets-native-region-and-point-move ()
  (with-temp-buffer
    (setq-local canvas-3d--question-target nil)
    (gnosis-test-with-db
     (let* ((file (gnosis-test-model-targets--fixture))
            (scene (gnosis-model--scene file))
            (context (list :scene scene :directory (file-name-directory file) :target "patch"
                           :counts (gnosis-model--validate-targets scene (file-name-directory file))))
            (gnosis-model--author-context context)
            (canvas-3d--question-target nil)
            (canvas-3d-selected-id nil))
       (cl-letf (((symbol-function 'gnosis-model--author-hit)
                  (lambda () '(:mesh "mesh" :face 0 :point (8 4 0))))
                 ((symbol-function 'canvas-3d--request) #'ignore))
         (gnosis-model-author-region-toggle)
         (should (equal '(1 0) (alist-get 'faces (gnosis-model-target (plist-get context :scene) "patch"))))
         (gnosis-model-author-region-toggle)
         (should (equal '(1) (alist-get 'faces (gnosis-model-target (plist-get context :scene) "patch"))))
         (setf (plist-get context :target) "tip")
         (gnosis-model-author-move)
         (should (equal "tip" (plist-get context :target)))
         (should (= 1 (alist-get 'tolerance (gnosis-model-target (plist-get context :scene) "tip")))))))))

(ert-deftest gnosis-model-targets-save-alias-omission-is-distinct ()
  (let (calls)
    (cl-letf (((symbol-function 'gnosis-add-thema--assert-common) #'ignore)
              ((symbol-function 'gnosis-model-fields) #'ignore)
              ((symbol-function 'gnosis-add-thema--dispatch) (lambda (&rest args) (push args calls))))
      (gnosis-model--save "id" "model-name" "Q" '("r") '("A") "" nil 0 nil)
      (gnosis-model--save "id" "model-name" "Q" '("r") '("A") "" nil 0 nil nil)
      (gnosis-model--save "id" "model-name" "Q" '("r") '("A") "" nil 0 nil '("Alias"))
      (should (equal (car (last (nth 0 calls))) '("Alias")))
      (should (= (length (nth 1 calls)) 10))
      (should (= (length (nth 2 calls)) 9)))))

(ert-deftest gnosis-model-targets-selection-retains-wrong-surface ()
  (gnosis-test-with-db
   (let* ((resource (gnosis-model-import (gnosis-test-model-targets--fixture)))
          (fields (gnosis-model-fields "model" (list resource "0" "0" "1") '("tip")))
          (process (make-pipe-process :name "gnosis-selection-test" :noquery t)))
     (unwind-protect
         (with-temp-buffer
           (let* ((canvas-3d--process process)
                  (canvas-3d--frame (list :owner process :seq 7))
                  (canvas-3d--busy nil) (canvas-3d--dirty nil)
                  (canvas-3d--selection (list :owner process :frame 7 :id "mesh"
                                              :mesh "mesh" :face 0 :point '(1 1 0)))
                  (before (copy-tree canvas-3d--selection))
                  (hit (gnosis-model-selection fields)))
             (should hit)
             (should-not (plist-get hit :id))
             (dolist (key '(:mesh :face :point :frame :owner))
               (should (equal (plist-get hit key) (plist-get before key))))
             (should (equal before canvas-3d--selection))
             (setq canvas-3d--selection (list :owner process :frame 7))
             (should-not (gnosis-model-selection fields))
             (setq canvas-3d--selection before canvas-3d--busy t)
             (should-error (gnosis-model-selection fields))))
       (delete-process process)))))

(ert-deftest gnosis-model-targets-object-click-accepts-distinct-target-id ()
  (gnosis-test-with-db
   (let* ((resource (gnosis-model-import (gnosis-test-model-targets--fixture)))
          (file (expand-file-name resource (gnosis-assets-root)))
          (scene (gnosis-model--scene file))
          (process (make-pipe-process :name "gnosis-author-test" :noquery t)))
     (unwind-protect
         (with-temp-buffer
           (let* ((context (list :depth 0 :target "whole" :scene scene
                                 :objects (gnosis-model--targets scene)
                                 :process process :reference resource :view '(0 0 1) :result nil))
                  (gnosis-model--author-context context)
                  (canvas-3d--process process)
                  (canvas-3d--frame (list :owner process :seq 1))
                  (canvas-3d--busy nil) (canvas-3d--dirty nil)
                  (canvas-3d-selected-id "mesh")
                  (canvas-3d--question-target nil)
                  (canvas-3d--yaw 0) (canvas-3d--pitch 0) (canvas-3d--zoom 1))
             (cl-letf (((symbol-function 'gnosis-model--author-check) #'ignore)
                       ((symbol-function 'recursion-depth) (lambda () 1))
                       ((symbol-function 'exit-recursive-edit) #'ignore))
               (gnosis-model-author-accept)
               (should (equal '("whole") (cadr (plist-get context :result)))))))
       (delete-process process)))))

(ert-deftest gnosis-model-targets-name-public-draft-save-attach ()
  (gnosis-test-with-db
   (save-window-excursion
     (let* ((resource (gnosis-model-import (gnosis-test-model-targets--fixture)))
            (fields (list (list resource "0" "0" "1") '("tip")))
            (gnosis-save-hook nil))
       (unwind-protect
           (cl-letf (((symbol-function 'gnosis-model--read-fields) (lambda (&rest _) fields)))
             (gnosis-add-model-thema "model-name")
             (insert "Name this landmark")
             (goto-char (point-max))
             (insert "\n** Accepted aliases\n- Apex\n")
             (gnosis-model-attach)
             (let ((entry (car (gnosis-export-parse-themata))))
               (should (equal "model-name" (downcase (nth 1 entry))))
               (should (equal '("Tip") (nth 4 entry)))
               (should (equal '("Apex") (nth 8 entry))))
             (call-interactively (key-binding (kbd "C-c C-c")))
             (let ((id (car (gnosis-select 'id 'themata nil t))))
               (should (equal '("Tip") (gnosis-get 'answer 'themata `(= id ,id))))
               (should (equal '("Apex") (gnosis-get 'accepted-aliases 'themata `(= id ,id))))
               (should (equal (cons resource '("tip" "0" "0" "1"))
                              (gnosis-get 'hypothesis 'themata `(= id ,id))))))
         (when (get-buffer "*Gnosis NEW*") (kill-buffer "*Gnosis NEW*")))))))

(ert-deftest gnosis-model-targets-author-nil-flag-accept-save-reopen ()
  (dolist (command '(gnosis-model-author-point gnosis-model-author-region
                     gnosis-model-author-edit gnosis-model-author-move
                     gnosis-model-author-region-toggle gnosis-model-author-remove))
    (gnosis-test-model-targets--author-roundtrip command "model" t)))

(ert-deftest gnosis-model-targets-author-drift-unchanged ()
  (gnosis-test-model-targets--author-roundtrip nil "model" nil 'geometry))

(ert-deftest gnosis-model-targets-author-drift-after-copy ()
  (gnosis-test-model-targets--author-roundtrip
   #'gnosis-model-author-edit "model" nil 'after))

(ert-deftest gnosis-model-targets-author-drift-copied-bytes ()
  ;; Restoring the source before copy-file returns defeats source-only checks.
  (gnosis-test-model-targets--author-roundtrip
   #'gnosis-model-author-edit "model" nil 'restore))

(ert-deftest gnosis-model-targets-author-drift-copy-quit ()
  (gnosis-test-model-targets--author-roundtrip
   #'gnosis-model-author-edit "model" nil 'quit))

(provide 'gnosis-test-model-targets)
;;; gnosis-test-model-targets.el ends here
