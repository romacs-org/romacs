;;; gnosis-test-model-camera.el --- Model camera and scene authoring tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Varied review cameras and click-to-author scene sessions.  Synthetic
;; triangles and imported fixtures; no renderer.

;;; Code:
(require 'ert)
(require 'gnosis-model-test-support)
(require 'gnosis-model-camera)

(defun gnosis-test-model-camera--pick ()
  "Select the other triangle through the authoring callback."
  (setq-local canvas-3d-selected-id "other")
  (run-hook-with-args 'gnosis-model-backend-selection-hook
                      (list :id "other" :frame 1 :owner canvas-3d--process)))

(defun gnosis-test-model-camera--occluder-scene ()
  "Import a low-poly scene whose single wall hides the target at negative yaw.
The target triangle is visible at yaw 0; at yaw -10 and beyond each of
its vertices projects inside the nearer wall triangle."
  (let ((dir (expand-file-name "occluder" gnosis-dir)))
    (make-directory dir t)
    (with-temp-file (expand-file-name "target.obj" dir)
      (insert "v -0.01 -0.01 0\nv 0.01 -0.01 0\nv 0 0.01 0\nf 1 2 3\n"))
    (with-temp-file (expand-file-name "wall.obj" dir)
      (insert "v 0.05 -0.5 0.5\nv 0.8 -0.5 0.5\nv 0.05 0.5 0.5\nf 1 2 3\n"))
    (with-temp-file (expand-file-name "scene.json" dir)
      (insert "{\"version\":2,\"objects\":[{\"id\":\"target\",\"label\":\"Target\",\"path\":\"target.obj\"},{\"id\":\"wall\",\"label\":\"Wall\",\"path\":\"wall.obj\"}],\"targets\":[{\"id\":\"target\",\"label\":\"Target\",\"mesh\":\"target\",\"kind\":\"object\"},{\"id\":\"wall\",\"label\":\"Wall\",\"mesh\":\"wall\",\"kind\":\"object\"},{\"id\":\"tip\",\"label\":\"Tip\",\"mesh\":\"target\",\"kind\":\"point\",\"face\":0,\"barycentric\":[0.34,0.33,0.33],\"tolerance\":0.01},{\"id\":\"patch\",\"label\":\"Patch\",\"mesh\":\"target\",\"kind\":\"region\",\"faces\":[0]}],\"initial_view\":[0,0,1],\"license\":\"CC0\",\"source\":\"Gnosis ERT fixture\"}"))
    (gnosis-model-import (expand-file-name "scene.json" dir))))

(defun gnosis-test-model-camera--import (name objects)
  "Import scene NAME of OBJECTS, a list of (ID . OBJ-TEXT), viewed at (0 0 1)."
  (let ((dir (expand-file-name name gnosis-dir)))
    (make-directory dir t)
    (pcase-dolist (`(,id . ,text) objects)
      (with-temp-file (expand-file-name (concat id ".obj") dir) (insert text)))
    (with-temp-file (expand-file-name "scene.json" dir)
      (insert (format "{\"objects\":[%s],\"initial_view\":[0,0,1],\"license\":\"CC0\",\"source\":\"Gnosis ERT fixture\"}"
                      (mapconcat (lambda (object)
                                   (format "{\"id\":\"%s\",\"label\":\"%s\",\"path\":\"%s.obj\"}"
                                           (car object) (capitalize (car object)) (car object)))
                                 objects ","))))
    (gnosis-model-import (expand-file-name "scene.json" dir))))

(defun gnosis-test-model-camera--views (reference target bounds)
  "Return the cameras prepared for a Name card on REFERENCE's TARGET."
  (plist-get (plist-get (gnosis-model-fields "model-name" (list reference target "0" "0" "1")
                                             '("Target") nil bounds)
                        :verified)
             :views))

(ert-deftest gnosis-model-camera-rejects-views-that-lose-the-target ()
  "One large wall triangle hiding the whole target rejects those cameras."
  (gnosis-test-with-db
    (let ((reference (gnosis-test-model-camera--occluder-scene)))
      (dolist (target '("target" "tip" "patch"))
        (ert-info (target)
          (let ((views (gnosis-test-model-camera--views reference target '(25 0 0))))
            (should (member '(25.0 0.0 1.0) views))
            (should-not (seq-find (lambda (view) (< (car view) 0)) views))))))
    (let* ((small "v -0.015 -0.015 0\nv 0.015 -0.015 0\nv 0 0.015 0\nf 1 2 3\n")
           (close (gnosis-test-model-camera--import
                   "close" `(("target" . ,small)
                             ("wall" . "v 0.02 -0.5 0.09\nv 0.5 -0.5 0.09\nv 0.02 0.5 0.09\nf 1 2 3\n")
                             ("background" . "v -1 -1 -0.7\nv 1 -1 -0.7\nv 0 1 -0.7\nf 1 2 3\n"))))
           ;; The one large face is last in a dense wall.
           (dense (gnosis-test-model-camera--import
                   "dense" `(("target" . ,small)
                             ("wall" . ,(concat "v 0.05 -0.5 0.5\nv 0.8 -0.5 0.5\nv 0.05 0.5 0.5\n"
                                                "v 0.75 -0.48 0.5\nv 0.76 -0.48 0.5\nv 0.75 -0.47 0.5\n"
                                                (mapconcat (lambda (_) "f 4 5 6\n") (number-sequence 1 4000) "")
                                                "f 1 2 3\n"))))))
      (pcase-dolist (`(,name ,scene) `(("barely nearer wall" ,close) ("dense wall" ,dense)))
        (ert-info (name)
          (let ((views (gnosis-test-model-camera--views scene "target" '(25 15 0.1))))
            (should (member '(25.0 0.0 1.0) views))
            (should-not (member '(-25.0 0.0 1.0) views))))))
    ;; A target near the picture edge keeps only views that leave it framed.
    (let* ((edge (gnosis-test-model-camera--import
                  "edge" '(("target" . "v 0.95 0 0.5\nv 0.951 0 0.5\nv 0.95 0.001 0.5\nf 1 2 3\n")
                           ("anchor" . "v -0.95 0 -0.5\nv 0 0.001 0\nv 0 -0.001 0\nf 1 2 3\n"))))
           (views (plist-get (plist-get (gnosis-model-fields "model-name" (list edge "target" "0" "0" "1.2")
                                                             '("Target") nil '(25 0 0))
                                        :verified)
                             :views)))
      (should (member '(-25.0 0.0 1.2) views))
      (should-not (member '(25.0 0.0 1.2) views)))
    ;; Without a visible baseline nothing is known: keep the authored camera.
    (should-not (gnosis-test-model-camera--views
                 (gnosis-test-model-camera--import
                  "hidden" '(("target" . "v -0.01 -0.01 0\nv 0.01 -0.01 0\nv 0 0.01 0\nf 1 2 3\n")
                             ("wall" . "v -0.5 -0.5 0.5\nv 0.5 -0.5 0.5\nv 0 0.5 0.5\nf 1 2 3\n")))
                 "target" '(25 0 0)))))

(ert-deftest gnosis-model-fields-prepare-views-within-bounds ()
  (gnosis-test-with-db
    (let ((reference (gnosis-model-import (gnosis-test-model--scene))))
      (should-not (plist-get (plist-get (gnosis-model-fields
                                         "model" (list reference "0" "-90" "1") '("triangle"))
                                        :verified)
                             :views))
      (pcase-dolist (`((,yaw ,pitch ,zoom) (,dyaw ,dpitch ,dzoom))
                     '(((0 -90 1) (20 10 0.1))
                       ((10.24 -90.24 1.004) (0.7 0.3 0.01))))
        (ert-info ((format "%s within %s" (list yaw pitch zoom) (list dyaw dpitch dzoom)))
          (let ((views (plist-get (plist-get (gnosis-model-fields
                                              "model" (mapcar (lambda (x) (format "%s" x))
                                                              (list reference yaw pitch zoom))
                                              '("triangle") nil (list dyaw dpitch dzoom))
                                             :verified)
                                  :views)))
            (should views)
            (dolist (view views)
              (should (<= (abs (- (nth 0 view) yaw)) dyaw))
              (should (<= (abs (- (nth 1 view) pitch)) dpitch))
              (should (<= (abs (- (nth 2 view) zoom)) (* dzoom zoom 1.000001)))
              (should-not (equal view (list yaw pitch zoom))))))))))

(ert-deftest gnosis-model-review-view-requires-current-bounds ()
  "Views prepared under other bounds fall back to the authored camera."
  (gnosis-test-with-db
    (let* ((id (gnosis-test-model--add))
           (fields (list :view '(0 -90 1)
                         :verified (list :views '((25 -90 1)) :camera '(25 15 0.1)))))
      (let ((gnosis-model-camera-variation '(25 15 0.1)))
        (should (equal (gnosis-model-review-view fields id) '(25 -90 1))))
      (let ((gnosis-model-camera-variation '(5 5 0.05)))
        (should (equal (gnosis-model-review-view fields id) '(0 -90 1)))))))

(ert-deftest gnosis-model-review-view-varies-by-review-count ()
  "Reviews step through prepared views; the off switch keeps the authored view."
  (gnosis-test-with-db
    (let* ((id (gnosis-test-model--add))
           (views '((5 -90 1) (-5 -90 1) (0 -85 1)))
           (fields (list :view '(0 -90 1)
                         :verified (list :views views
                                         :camera gnosis-model-camera-variation)))
           (first (gnosis-model-review-view fields id))
           (seen (list first)))
      (should (equal first (gnosis-model-review-view fields id)))
      (dotimes (n 2)
        (gnosis-scheduler-accept-review (gnosis-scheduler-event-id) id (quote success)
                                        (+ 1780000000000000 n) (gnosis--today-int))
        (push (gnosis-model-review-view fields id) seen))
      ;; Three reviews step through the three prepared views and no other.
      (should-not (cl-set-exclusive-or views seen :test #'equal))
      (let ((gnosis-model-camera-variation nil))
        (should (equal (gnosis-model-review-view fields id) '(0 -90 1))))
      (should (equal (gnosis-model-review-view (list :view '(0 -90 1) :verified nil) id)
                     '(0 -90 1))))))

(ert-deftest gnosis-model-author-scene-saves-find-and-name-cards ()
  "Click, key, next: each key saves a card at the current camera."
  (gnosis-test-with-db
    (save-window-excursion
      (let* ((reference (gnosis-model-import (gnosis-test-model--scene)))
             (prompts nil)
             (depth 0))
        (cl-letf (((symbol-function 'gnosis-model-open) #'gnosis-test-model--canvas)
                  ((symbol-function 'gnosis-model--canvas-size) (lambda () 400))
                  ((symbol-function 'canvas-3d--request) #'ignore)
                  ((symbol-function 'recursion-depth) (lambda () depth))
                  ((symbol-function 'read-string)
                   (lambda (prompt &optional initial &rest _)
                     (push (cons prompt initial) prompts) initial))
                  ((symbol-function 'recursive-edit)
                   (lambda ()
                     (setq depth 1)
                     (should (string-match-p "F find card.*0 saved"
                                             (gnosis-model--author-header)))
                     (should-error (call-interactively (key-binding (kbd "F")))
                                   :type 'user-error)
                     (gnosis-test-model-camera--pick)
                     (setq canvas-3d--yaw 347.5 canvas-3d--pitch 315 canvas-3d--zoom 1.25)
                     (call-interactively (key-binding (kbd "F")))
                     (call-interactively (key-binding (kbd "N")))
                     (should (string-match-p "2 saved" (gnosis-model--author-header)))
                     ;; RET would end the session with an unsaved result.
                     (should (eq (key-binding (kbd "RET")) 'ignore))
                     (setf (plist-get gnosis-model--author-context :cancelled) t))))
          (should (= 2 (gnosis-model-author-scene reference '("anatomy")))))
        (should (equal (reverse prompts)
                       '(("Find card question: " . "Click the other triangle.")
                         ("Name card answer: " . "Other triangle"))))
        (should (equal (sort (gnosis-select '[type keimenon hypothesis answer] 'themata)
                             (lambda (a b) (string< (car a) (car b))))
                       `(("model" "Click the other triangle."
                          (,reference "-12.5" "-45" "1.25") ("other"))
                         ("model-name" "Name the highlighted structure."
                          (,reference "other" "-12.5" "-45" "1.25") ("Other triangle")))))
        (should (equal (gnosis-select 'tag 'thema-tag nil t) '("anatomy" "anatomy")))))))

(ert-deftest gnosis-model-author-scene-quit-without-cards-is-cancelled ()
  (gnosis-test-with-db
    (save-window-excursion
      (let ((reference (gnosis-model-import (gnosis-test-model--scene))))
        (cl-letf (((symbol-function 'gnosis-model-open) #'gnosis-test-model--canvas)
                  ((symbol-function 'gnosis-model--canvas-size) (lambda () 400))
                  ((symbol-function 'recursive-edit)
                   (lambda () (setf (plist-get gnosis-model--author-context :cancelled) t))))
          (should-error (gnosis-model-author-scene reference nil) :type 'user-error)
          (should-error (gnosis-model-author-scene reference '("bad tag")) :type 'user-error)
          (should-error (gnosis-model-author-scene (concat (make-string 64 ?0) "/scene.json") nil)
                        :type 'user-error))
        (should-not (gnosis-select '* 'themata))
        (should-not (gnosis-model--scene-resources))
        (gnosis-add-thema-fields "model" "Find" (list reference "0" "-90" "1") '("triangle")
                                 "" nil 0 nil)
        (should (equal (gnosis-model--scene-resources)
                       `((,(format "Triangle (2 objects, %s)" (substring reference 0 8))
                          . ,reference))))))))

(provide 'gnosis-test-model-camera)
;;; gnosis-test-model-camera.el ends here
