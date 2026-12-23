;;; gnosis-test-model-targets.el --- Surface targets -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Deterministic geometry, revision and ownership contracts.
;;; Code:
(require 'ert)
(require 'gnosis-model)
(require 'gnosis-model-test-support)
(require 'gnosis-export-import)

(ert-deftest gnosis-model-targets-topology-and-domain-policy ()
  (gnosis-test-with-db
   (let* ((file (gnosis-test-model-targets--fixture))
          (validated (gnosis-model--scene file nil nil t))
          (scene (plist-get validated :manifest))
          (points (plist-get validated :points))
          (obj (expand-file-name "surface.obj" (file-name-directory file))))
     (should (equal (romacs-model-obj-triangle obj 1) '((0.0 0.0 0.0) (10.0 10.0 0.0) (0.0 10.0 0.0))))
     ;; TARGET, the surface hit, the target it answers.
     (pcase-dolist (`(,target ,hit ,found)
                    '(("whole" (:mesh "mesh" :face 0 :point (8 4 0)) "whole")
                      ("tip" (:mesh "mesh" :face 0 :point (8 4 0)) "tip")
                      ("patch" (:mesh "mesh" :face 0 :point (8 4 0)) nil)
                      ("patch" (:mesh "mesh" :face 1) "patch")
                      ("tip" (:mesh "mesh" :face 0 :point (9.01 4 0)) nil)
                      ("tip" (:mesh "other" :face 0 :point (8 4 0)) nil)))
       (ert-info ((format "%s hit %S" target hit))
         (should (equal (gnosis-model--candidate scene nil target hit points) found)))))))

(ert-deftest gnosis-model-targets-fields-pinned-and-name ()
  (gnosis-test-with-db
   (let* ((resource (gnosis-model-import (gnosis-test-model-targets--fixture)))
          (find (gnosis-model-fields "model" (list resource "0" "0" "1") '("tip")))
          (name (gnosis-model-fields "model-name" (list resource "tip" "0" "0" "1") '("Authored text"))))
     (should (eq (plist-get find :response) 'find))
     (should (eq (plist-get name :response) 'name))
     (should (equal (plist-get name :answer) "Authored text"))
     (should (equal (plist-get find :scene) (plist-get name :scene)))
     (should-error (gnosis-model-fields "model-name" (list resource "unknown" "0" "0" "1") '("Text")))
     (with-temp-file (expand-file-name "surface.obj" (file-name-directory (plist-get name :scene)))
       (insert "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n"))
     (should-error (gnosis-model-fields "model-name" (list resource "tip" "0" "0" "1") '("Text"))))))

(ert-deftest gnosis-model-targets-invalid-manifests-refused ()
  (gnosis-test-with-db
   (let* ((file (gnosis-test-model-targets--fixture))
          (original (gnosis-model--scene file))
          (dir (file-name-directory file)))
     ;; Target index (nil: the manifest itself), key, bad value.
     (pcase-dolist (`(,index ,key . ,value)
                    '((nil version . 3) (nil targets)
                      (1 face . 2) (1 barycentric 0 0 0) (1 tolerance . 0)
                      (1 kind . "unknown") (1 mesh . "absent")))
       (let ((scene (copy-tree original)))
         (setf (alist-get key (if index (nth index (alist-get 'targets scene)) scene)) value)
         (ert-info ((format "%s %S" key value))
           (should-error (gnosis-model--validate-targets scene dir))))))))

(ert-deftest gnosis-model-targets-author-ids-are-never-reused ()
  (let ((context (list :used-ids (list "landmark-1" "landmark-3"))))
    (should (equal "landmark-2" (gnosis-model--author-id context)))
    (should (equal "landmark-4" (gnosis-model--author-id context)))))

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
         ;; RET at both prompts keeps the current label and tolerance.
         (let ((before (copy-tree (plist-get context :scene))))
           (cl-letf (((symbol-function 'read-string)
                      (lambda (_ &optional initial &rest _) (or initial "")))
                     ((symbol-function 'read-number)
                      (lambda (_ &optional default &rest _) default)))
             (gnosis-model-author-edit))
           (should (equal before (plist-get context :scene))))
         (let ((before (copy-tree (plist-get context :scene))))
           (cl-letf (((symbol-function 'read-number) (lambda (&rest _) (signal 'quit nil))))
             (should (eq 'cancelled (condition-case nil (gnosis-model-author-edit) (quit 'cancelled)))))
           (should (equal before (plist-get context :scene))))
         (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
           (gnosis-model-author-remove))
         (should-error (gnosis-model-target (plist-get context :scene) "tip"))
         (should (equal original (gnosis-model--scene file))))))))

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

(ert-deftest gnosis-model-targets-obj-invalid-topology ()
  (let ((file (make-temp-file "gnosis-invalid-" nil ".obj")))
    (unwind-protect
        (dolist (text '("v 0 0 0\nv 1 0 0\nv 2 0 0\nf 1 2 3\n"
                        "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 4\n"
                        "v NaN 0 0\nf 1 1 1\n"))
          (with-temp-file file (insert text))
          (should-error (romacs-model-obj-triangle file)))
      (delete-file file))))

(ert-deftest gnosis-model-targets-nearest-point-before-id ()
  (gnosis-test-with-db
   (let* ((file (gnosis-test-model-targets--fixture))
          (scene (gnosis-model--scene file))
          (tip (copy-tree (gnosis-model-target scene "tip")))
          (near (copy-tree tip))
          (tri (romacs-model-obj-triangle
                (expand-file-name "surface.obj" (file-name-directory file)) 0))
          (geometry (list (cons "mesh" (vector tri)))))
     (setf (alist-get 'id tip) "a-far"
           (alist-get 'tolerance tip) 10
           (alist-get 'id near) "z-near"
           (alist-get 'barycentric near) '(0.1 0.5 0.4)
           (alist-get 'tolerance near) 10
           (alist-get 'targets scene) (list tip near))
     (gnosis-model--validate-targets scene (file-name-directory file))
     (should (equal "z-near" (gnosis-model--candidate
                              scene geometry "a-far" '(:mesh "mesh" :face 0 :point (9 4 0)))))
     (should (equal "a-far" (gnosis-model--candidate
                             scene geometry "z-near" '(:mesh "mesh" :face 0 :point (8.5 4 0)))))
     ;; Verified points make a hit cost no coordinate reconstruction.
     (let ((points (mapcar (lambda (target) (cons (alist-get 'id target) (gnosis-model--point target (vector tri))))
                           (list tip near))))
       (cl-letf (((symbol-function 'gnosis-model--point)
                  (lambda (&rest _) (ert-fail "Reconstructed a verified point"))))
         (should (equal "z-near" (gnosis-model--candidate
                                  scene nil "a-far" '(:mesh "mesh" :face 0 :point (9 4 0)) points))))))))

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
             (should-error (gnosis-model-selection fields))
             ;; A pick outliving its renderer is refused, not reused.
             (setq canvas-3d--busy nil)
             (delete-process process)
             (should-error (gnosis-model-selection fields))))
       (delete-process process)))))

(ert-deftest gnosis-model-targets-import-v2-starts-with-target-id ()
  (gnosis-test-with-db
   (let* ((resource (gnosis-model-import (gnosis-test-model-targets--fixture)))
          (current-prefix-arg '(4)))
     (cl-letf (((symbol-function 'gnosis-model--read-source) (lambda (_) resource))
               ((symbol-function 'gnosis-model--read-numeric) #'list))
       (should (equal '("whole") (cadr (gnosis-model--read-fields))))))))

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

(ert-deftest gnosis-model-targets-author-accept-save-reopen ()
  (pcase-dolist (`(,command ,type)
                 '((gnosis-model-author-point "model")
                   (gnosis-model-author-region "model-name")
                   (gnosis-model-author-edit "model-name")
                   (gnosis-model-author-move "model")
                   (gnosis-model-author-region-toggle "model-name")
                   (gnosis-model-author-remove "model")
                   (nil "model")))
    (ert-info ((format "%s as %s" command type))
      (gnosis-test-model-targets--author-roundtrip command type))))

(ert-deftest gnosis-model-targets-author-drift-refuses-and-retries ()
  ;; `restore' puts the source back before copy-file returns, which defeats
  ;; source-only checks.
  (pcase-dolist (`(,command ,fault)
                 '((gnosis-model-author-edit geometry)
                   (gnosis-model-author-edit manifest)
                   (gnosis-model-author-point geometry)
                   (nil geometry)
                   (gnosis-model-author-edit copy)
                   (gnosis-model-author-edit after)
                   (gnosis-model-author-edit restore)
                   (gnosis-model-author-edit quit)))
    (ert-info ((format "%s under %s drift" command fault))
      (gnosis-test-model-targets--author-roundtrip command "model" nil fault))))

(provide 'gnosis-test-model-targets)
;;; gnosis-test-model-targets.el ends here
