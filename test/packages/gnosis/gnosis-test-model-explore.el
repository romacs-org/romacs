;;; gnosis-test-model-explore.el --- Model explorer dissection and aim -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; The explorer's display state as data: version 2 scenes name every
;; mesh through fallback object targets; isolate, hide, fade, show-all
;; and palette commands and their undo; agents re-aiming an open viewer in
;; place; a panned view never saving a card; and a viewer shown beside
;; the learner's window without taking it.  Batch has no renderer, so the
;; stand-in backend of gnosis-model-test-support.el draws, and display
;; requests are recorded.

;;; Code:
(require 'ert)
(require 'gnosis-agent-model)
(require 'gnosis-model-explore)
(require 'gnosis-model-test-support)

(defun gnosis-test-model-explore--v2 (targets)
  "A version 2 scene of meshes a, b and c with authored TARGETS."
  `((version . 2)
    (objects ((id . "a") (label . "A")) ((id . "b") (label . "B")) ((id . "c") (label . "C")))
    (targets ,@targets)))

(ert-deftest gnosis-model-explore-v2-scenes-name-untargeted-meshes ()
  (let* ((whole-a '((id . "whole-a") (label . "Whole A") (mesh . "a") (kind . "object")))
         (tip-b '((id . "tip") (label . "Tip") (mesh . "b") (kind . "point")))
         (named-c '((id . "c") (label . "Patch") (mesh . "b") (kind . "region")))
         (scene (gnosis-test-model-explore--v2 (list whole-a tip-b named-c)))
         (ids (lambda (scene) (mapcar (lambda (target) (alist-get 'id target))
                                      (gnosis-model--targets scene)))))
    ;; a has an authored object target and c's ID is taken: only b falls back.
    (should (equal (funcall ids scene) '("whole-a" "tip" "c" "b")))
    (should (equal (car (last (gnosis-model--targets scene)))
                   '((id . "b") (label . "B") (mesh . "b") (kind . "object"))))
    ;; Validation and authoring see only what the scene holds.
    (should (equal (gnosis-model--authored-targets scene) (list whole-a tip-b named-c)))
    (should (equal (funcall ids (gnosis-test-model-explore--v2 (list tip-b))) '("tip" "a" "b" "c")))
    ;; Legacy scenes keep projecting each object once.
    (should (equal (funcall ids (assq-delete-all 'version (copy-tree scene))) '("a" "b" "c")))))

(defconst gnosis-test-model-explore--cue-room 7
  "Cue targets the stand-in viewers paint, as the native renderer does.")

(defmacro gnosis-test-model-explore--stubbed (&rest body)
  "Run BODY in a disposable database with a stand-in renderer.
Viewers open on the stand-in canvas and paint
`gnosis-test-model-explore--cue-room' cues; `drawn' and `cued' hold
the display and cue requests, latest first."
  (declare (indent 0))
  `(gnosis-test-with-db
     (let ((drawn nil) (cued nil)
           (snapshot (symbol-function 'gnosis-model-backend-snapshot)))
       (cl-letf (((symbol-function 'gnosis-model-open) #'gnosis-test-model--canvas)
                 ((symbol-function 'gnosis-model--canvas-size) (lambda () 512))
                 ((symbol-function 'gnosis-model-explore--beside-size) (lambda () 512))
                 ((symbol-function 'gnosis-agent-model--status) (lambda () '(:available t :reason nil)))
                 ((symbol-function 'gnosis-model-backend-snapshot)
                  (lambda () (append (list :cue-room gnosis-test-model-explore--cue-room)
                                     (funcall snapshot))))
                 ((symbol-function 'gnosis-model-backend-display)
                  (lambda (display) (push display drawn) t))
                 ((symbol-function 'gnosis-model-backend-cue)
                  (lambda (targets) (push targets cued) t)))
         ,@body))))

(defmacro gnosis-test-model-explore--viewer (scene &rest body)
  "Run BODY in a stand-in viewer of SCENE, a scene file form, or the
target fixture when nil.  `viewer' is its id, `resource' its scene and
`drawn' and `cued' as in `gnosis-test-model-explore--stubbed'."
  (declare (indent 1))
  `(gnosis-test-model-explore--stubbed
     (let* ((resource (gnosis-model-import (or ,scene (gnosis-test-model-targets--fixture))))
            (viewer (gnosis-model-explore-open resource)))
       (unwind-protect (with-current-buffer (gnosis-model-explore--buffer viewer) ,@body)
         (ignore-errors (gnosis-model-explore-close viewer))))))

(defun gnosis-test-model-explore--shared-ids ()
  "Write a scene whose authored target `c' sits on mesh b, not mesh c.
Return its file.  Target `tip-a' is a point on mesh a."
  (let ((dir (expand-file-name "shared-ids" gnosis-dir)))
    (make-directory dir t)
    (with-temp-file (expand-file-name "tri.obj" dir)
      (insert "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n"))
    (with-temp-file (expand-file-name "scene.json" dir)
      (insert "{\"version\":2,\"objects\":["
              "{\"id\":\"a\",\"label\":\"A\",\"path\":\"tri.obj\"},"
              "{\"id\":\"b\",\"label\":\"B\",\"path\":\"tri.obj\"},"
              "{\"id\":\"c\",\"label\":\"C\",\"path\":\"tri.obj\"}],"
              "\"targets\":[{\"id\":\"c\",\"label\":\"On B\",\"mesh\":\"b\",\"kind\":\"object\"},"
              "{\"id\":\"tip-a\",\"label\":\"Tip\",\"mesh\":\"a\",\"kind\":\"point\","
              "\"face\":0,\"barycentric\":[0.2,0.4,0.4],\"tolerance\":0.1}],"
              "\"initial_view\":[0,0,1],\"license\":\"CC0\",\"source\":\"Original test fixture\"}"))
    (expand-file-name "scene.json" dir)))

(defun gnosis-test-model-explore--mcp (&rest pairs)
  "Call the `gnosis_model' MCP tool with argument PAIRS; return its result."
  (require 'romacs-agent-gnosis)
  (let ((tool (alist-get "gnosis_model" romacs-mcp-tools nil nil #'equal))
        (arguments (apply #'romacs-mcp--object pairs)))
    (romacs-mcp--arguments (plist-get tool :schema) arguments)
    (json-parse-string (funcall (plist-get tool :handler) arguments)
                       :object-type 'plist :false-object :false :null-object nil)))

(ert-deftest gnosis-model-explore-commands-dissect-the-pick-and-undo ()
  (gnosis-test-model-explore--viewer (gnosis-test-model-explore--shared-ids)
    (cl-flet ((on (mesh command)
                (setf (plist-get gnosis-model-explore--state :pick) (list :mesh mesh))
                (funcall command)
                (car drawn)))
      (should-error (gnosis-model-explore-hide) :type 'user-error)
      (should (equal (on "c" #'gnosis-model-explore-hide) '((:mesh "c" :mode hidden))))
      (should (equal (on "a" #'gnosis-model-explore-fade)
                     '((:mesh "a" :mode ghost) (:mesh "c" :mode hidden))))
      ;; Isolating fades the other shown meshes and keeps hidden ones hidden.
      (should (equal (on "a" #'gnosis-model-explore-isolate)
                     '((:mesh "b" :mode ghost) (:mesh "c" :mode hidden))))
      (let ((display (plist-get (gnosis-model-explore-observe viewer) :display)))
        (should (equal (plist-get display :hidden) '("c")))
        (should (equal (plist-get display :ghost) '("b"))))
      (should (equal (on "b" (lambda () (gnosis-model-explore-isolate t)))
                     '((:mesh "a" :mode hidden) (:mesh "c" :mode hidden))))
      (gnosis-model-explore-show-all)
      (should-not (car drawn))
      (let ((gnosis-model-explore-palettes '(nil ("#111111" "#222222"))))
        (gnosis-model-explore-palette)
        (should (equal (car drawn) '((:mesh "a" :mode visible :color "#111111")
                                     (:mesh "b" :mode visible :color "#222222")
                                     (:mesh "c" :mode visible :color "#111111"))))
        (gnosis-model-explore-palette)
        (should-not (car drawn)))
      (dotimes (_ 3) (gnosis-model-explore-undo))
      (should (equal (car drawn) '((:mesh "a" :mode hidden) (:mesh "c" :mode hidden))))
      (dotimes (_ 3) (gnosis-model-explore-undo))
      (should (equal (car drawn) '((:mesh "c" :mode hidden))))
      (gnosis-model-explore-undo)
      (should-error (gnosis-model-explore-undo) :type 'user-error)
      (should (equal (plist-get (gnosis-model-explore-observe viewer) :display)
                     gnosis-model-explore--whole)))))

(ert-deftest gnosis-model-card-views-refuse-a-panned-camera ()
  (gnosis-test-model-explore--viewer nil
    (setf (plist-get gnosis-model-explore--state :pick)
          '(:mesh "mesh" :targets ((:id "whole" :label "Whole" :kind "object"))))
    (let ((snapshot (symbol-function 'gnosis-model-backend-snapshot))
          (target '(0 0 0)))
      (cl-letf (((symbol-function 'gnosis-model-backend-snapshot)
                 (lambda () (append (list :ready t :view '(10 20 2) :target target) (funcall snapshot))))
                ((symbol-function 'read-string) (lambda (&rest _) (error "Prompted"))))
        (should (equal (gnosis-model--card-view) '(10 20 2)))
        (setq target '(0 -0.5 0))
        (should-error (gnosis-model--card-view) :type 'user-error)
        (should-error (gnosis-model-explore-save-find) :type 'user-error)))))

(ert-deftest gnosis-agent-model-aim-re-aims-an-open-viewer-in-place ()
  (gnosis-test-model-explore--viewer nil
    (let* ((viewers (gnosis-model-explore-viewers))
           (seen (gnosis-agent-model-aim
                  viewer :view [30 -60 2] :labels :false :highlight ["tip"]
                  :layers [(:target "patch" :color "#00ff00")]
                  :display '(:hidden ["tip"] :ghost [] :colors [(:id "mesh" :color "#0000ff")]))))
      (should (equal (gnosis-model-explore-viewers) viewers))
      (should (equal (plist-get seen :view) [30 -60 2]))
      (should (eq (plist-get seen :labels) :false))
      (should (equal (plist-get seen :highlight) ["tip"]))
      (should (equal (plist-get seen :layers) [(:target "patch" :color "#00ff00")]))
      (should (equal (plist-get seen :display)
                     '(:hidden ["mesh"] :ghost [] :colors [(:id "mesh" :color "#0000ff")])))
      (should (equal (mapcar (lambda (target) (list (alist-get 'id target) (alist-get 'color target)))
                             (car cued))
                     '(("tip" nil) ("patch" "#00ff00"))))
      (should (equal (car drawn) '((:mesh "mesh" :mode hidden :color "#0000ff"))))
      ;; Keys left out keep their state.
      (let ((again (gnosis-agent-model-aim viewer :highlight ["whole"])))
        (should (equal (plist-get again :layers) [(:target "patch" :color "#00ff00")]))
        (should (equal (mapcar (lambda (target) (alist-get 'id target)) (car cued)) '("whole" "patch"))))
      (let ((again (gnosis-agent-model-aim viewer :layers [(:target "tip" :color "#00ff00")])))
        (should (equal (plist-get again :highlight) ["whole"])))
      (setq seen (gnosis-agent-model-aim viewer :highlight ["tip"]
                                         :layers [(:target "patch" :color "#00ff00")]))
      ;; One bad key refuses the whole aim and changes nothing.
      (dolist (bad '((:view [0 0 99]) (:highlight ["absent"]) (:display (:hidden ["absent"]))
                     (:layers [(:target "tip" :color "no-such-colour-xyz")]) (:zoom 2)
                     (:display (:hide ["mesh"]))
                     (:display (:colors [(:id "mesh" :colour "#ff0000")]))
                     (:layers [(:target "tip" :color "#ff0000" :alpha 0.5)])))
        (ert-info ((format "%S" bad))
          (should-error (apply #'gnosis-agent-model-aim viewer :labels t bad) :type 'user-error)))
      (should-error (gnosis-agent-model-display viewer '(:hidden [] :palette 2)) :type 'user-error)
      (should (equal (gnosis-agent-model-observe viewer) seen))
      (should (equal (plist-get (gnosis-agent-model-display viewer '(:ghost ["mesh"])) :display)
                     '(:hidden [] :ghost ["mesh"] :colors [])))
      (gnosis-model-explore-undo)
      (should (equal (plist-get (gnosis-agent-model-observe viewer) :display)
                     '(:hidden ["mesh"] :ghost [] :colors [(:id "mesh" :color "#0000ff")]))))))

(ert-deftest gnosis-agent-model-show-keeps-the-learner-s-two-windows ()
  (gnosis-test-model-explore--stubbed
    (let ((resource (gnosis-model-import (gnosis-test-model-targets--fixture)))
          (chat (get-buffer-create " *test chat*"))
          (review (get-buffer-create " *test review*")))
      (save-window-excursion
        (delete-other-windows)
        (set-window-buffer (selected-window) chat)
        (let* ((chat-window (selected-window))
               (review-window (split-window-right)))
          (set-window-buffer review-window review)
          (let* ((viewer (plist-get (gnosis-agent-model-show resource) :viewer))
                 (shown (get-buffer-window (gnosis-model-explore--buffer viewer))))
            (unwind-protect
                (progn
                  (should (eq (selected-window) chat-window))
                  (should (eq (window-buffer chat-window) chat))
                  (should (window-live-p review-window))
                  (should (eq (window-buffer review-window) review))
                  (should (and shown (not (memq shown (list chat-window review-window))))))
              (gnosis-model-explore-close viewer)
              (kill-buffer chat)
              (kill-buffer review))))))))

(ert-deftest gnosis-agent-model-show-refuses-rather-than-cover-a-window ()
  (gnosis-test-model-explore--stubbed
    (let ((resource (gnosis-model-import (gnosis-test-model-targets--fixture)))
          (chat (get-buffer-create " *test chat*"))
          (review (get-buffer-create " *test review*"))
          (buffers (buffer-list)))
      (save-window-excursion
        (delete-other-windows)
        (set-window-buffer (selected-window) chat)
        (let* ((chat-window (selected-window))
               (review-window (split-window-right)))
          (set-window-buffer review-window review)
          ;; No side window can be made: nothing else may take its place.
          (cl-letf (((symbol-function 'display-buffer-in-side-window) #'ignore))
            (should (string-match-p "No room"
                                    (condition-case err (gnosis-agent-model-show resource)
                                      (user-error (error-message-string err))))))
          (should (eq (selected-window) chat-window))
          (should (equal (mapcar #'window-buffer (window-list)) (list chat review)))
          (should-not (gnosis-model-explore-viewers))
          (should (equal (seq-filter #'buffer-live-p buffers) (buffer-list)))
          (kill-buffer chat)
          (kill-buffer review))))))

(ert-deftest gnosis-agent-model-aim-refuses-more-cues-than-fit-changing-nothing ()
  (gnosis-test-model-explore--viewer nil
    (let ((before (gnosis-agent-model-aim viewer :highlight ["tip"]))
          (requests (length cued)))
      (should (string-match-p
               "at most 7"
               (condition-case err
                   (gnosis-agent-model-aim viewer :view [45 10 3] :labels :false
                                           :highlight ["tip" "patch" "whole" "tip"]
                                           :layers [(:target "patch" :color "#00ff00")
                                                    (:target "whole" :color "#0000ff")
                                                    (:target "tip" :color "#ff0000")
                                                    (:target "patch" :color "#ffff00")])
                 (user-error (error-message-string err)))))
      (should (= (length cued) requests))
      (should (equal (gnosis-agent-model-observe viewer) before))
      ;; Seven fit: one more than the room is the line.
      (gnosis-agent-model-aim viewer :highlight ["tip" "patch" "whole" "tip" "patch" "whole" "tip"])
      (should (= (length (car cued)) 7)))))

(ert-deftest gnosis-agent-model-display-ids-name-meshes-first ()
  (gnosis-test-model-explore--viewer (gnosis-test-model-explore--shared-ids)
    (let ((seen (gnosis-agent-model-display viewer '(:hidden ["c"] :ghost ["tip-a"]))))
      ;; Mesh c, not mesh b under target c; target tip-a stands for mesh a.
      (should (equal (car drawn) '((:mesh "a" :mode ghost) (:mesh "c" :mode hidden))))
      (should (equal (plist-get seen :display) '(:hidden ["c"] :ghost ["a"] :colors [])))
      ;; What observe says, sent back, draws the same.
      (gnosis-agent-model-display viewer (plist-get seen :display))
      (should (equal (car drawn) '((:mesh "a" :mode ghost) (:mesh "c" :mode hidden))))
      (should (equal (plist-get (gnosis-agent-model-observe viewer) :display) (plist-get seen :display))))))

(ert-deftest gnosis-model-mcp-tool-shows-aims-and-displays-a-viewer ()
  (gnosis-test-model-explore--stubbed
    (let* ((resource (gnosis-model-import (gnosis-test-model-targets--fixture)))
           (shown (gnosis-test-model-explore--mcp "action" "show" "resource" resource
                                                  "highlight" ["tip"]))
           (viewer (plist-get shown :viewer)))
      (unwind-protect
          (let ((aimed (gnosis-test-model-explore--mcp
                        "action" "aim" "viewer" viewer "view" [30 -60 2] "labels" :false
                        "layers" (vector (romacs-mcp--object "target" "patch" "color" "#00ff00")))))
            (should (equal (plist-get shown :highlight) ["tip"]))
            (should (equal (plist-get aimed :view) [30 -60 2]))
            (should (eq (plist-get aimed :labels) :false))
            (should (equal (plist-get aimed :highlight) ["tip"]))
            (should (equal (plist-get aimed :layers) [(:target "patch" :color "#00ff00")]))
            (let ((displayed (gnosis-test-model-explore--mcp
                              "action" "display" "viewer" viewer
                              "display" (romacs-mcp--object "ghost" ["mesh"]))))
              (should (equal (plist-get displayed :display) '(:hidden [] :ghost ["mesh"] :colors [])))
              (should (equal (car drawn) '((:mesh "mesh" :mode ghost)))))
            (should-error (gnosis-test-model-explore--mcp "action" "aim" "viewer" viewer "resource" resource)))
        (gnosis-model-explore-close viewer)))))

(provide 'gnosis-test-model-explore)
;;; gnosis-test-model-explore.el ends here
