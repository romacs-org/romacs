;;; gnosis-test-image-targets.el --- Image viewer and target editor -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Editing keys and viewer ownership; graphical acceptance is a separate gate.
;;; Code:
(require 'ert)
(require 'gnosis-image)
(require 'dom)
(require 'gnosis-image-test-support)

;;; Editing

(defmacro gnosis-test-image-targets--scene (&rest body)
  "Evaluate BODY with a disposable real raster SCENE."
  (declare (indent 0) (debug t))
  `(let* ((directory (make-temp-file "gnosis-image-targets-" t))
          (file (expand-file-name "atlas.png" directory))
          (coding-system-for-write 'no-conversion))
     (unwind-protect
         (progn
           (gnosis-test-image--file file)
           (let ((scene `((path . ,file) (width . 8) (height . 6)
                          (regions . ,(copy-tree gnosis-test-image-targets--regions)))))
             (ignore scene)
             ,@body))
       (delete-directory directory t))))

(defmacro gnosis-test-image-targets--editor (&rest body)
  "Run BODY in an owned editor, replacing only raster display."
  (declare (indent 0) (debug t))
  `(gnosis-test-image-targets--scene
     (save-window-excursion
       (with-temp-buffer
         (switch-to-buffer (current-buffer))
         (gnosis-image-mode)
         (setq gnosis-image--scene scene
               gnosis-image--regions (copy-tree gnosis-test-image-targets--regions)
               gnosis-image--purpose 'edit gnosis-image--selection "artery")
         (cl-letf (((symbol-function 'svg-image)
                    (lambda (&rest _) '(image :type svg :data "<svg/>"))))
           ,@body)))))

(ert-deftest gnosis-image-targets-native-edit-and-stable-identity ()
  (gnosis-test-image-targets--editor
    (execute-kbd-macro "n")
    (should (= 1 gnosis-image--rectangle))
    (should (equal "artery" gnosis-image--selection))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "2: Vein")))
      (execute-kbd-macro "r"))
    (should (equal "vein" gnosis-image--selection))
    (should (= 1 gnosis-image--rectangle))
    (should (= 1 (length (gnosis-image--region-rectangles (car gnosis-image--regions)))))
    (should (= 2 (length (gnosis-image--region-rectangles (cadr gnosis-image--regions)))))
    (execute-kbd-macro "d")
    (should (= 1 (length (gnosis-image--region-rectangles (cadr gnosis-image--regions)))))
    (let ((before (copy-tree gnosis-image--regions)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil))) (execute-kbd-macro "D"))
      (should (equal before gnosis-image--regions)))
    (cl-letf (((symbol-function 'read-string)
               (lambda (_ &optional initial &rest _)
                 (should (equal "Vein" initial))
                 "Renamed")))
      (execute-kbd-macro "l"))
    (should (equal "vein" (alist-get 'id (cadr gnosis-image--regions))))
    (should (equal "Renamed" (alist-get 'label (cadr gnosis-image--regions))))))

(ert-deftest gnosis-image-targets-drag-add-no-id-recycling ()
  (gnosis-test-image-targets--editor
    (cl-letf (((symbol-function 'gnosis-image--position) #'identity)
              ((symbol-function 'event-start) (lambda (_) '(0.4 . 0.4)))
              ((symbol-function 'event-end) (lambda (_) '(0.5 . 0.5)))
              ((symbol-function 'read-string) (lambda (&rest _) "New")))
      (funcall (keymap-lookup gnosis-image-mode-map "S-<drag-mouse-1>") 'drag)
      (should (equal "artery" gnosis-image--selection))
      (should (= 3 (length (gnosis-image--region-rectangles (car gnosis-image--regions)))))
      (funcall (keymap-lookup gnosis-image-mode-map "<drag-mouse-1>") 'drag)
      (should (equal "region-1" gnosis-image--selection))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))) (execute-kbd-macro "D"))
      (funcall (keymap-lookup gnosis-image-mode-map "<drag-mouse-1>") 'drag)
      (should (equal "region-2" gnosis-image--selection)))))

(ert-deftest gnosis-image-targets-reassign-new-last-and-no-op ()
  (gnosis-test-image-targets--editor
    (setq gnosis-image--selection "vein")
    (let ((before (copy-tree gnosis-image--regions)))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "2: Vein")))
        (execute-kbd-macro "r"))
      (should (equal before gnosis-image--regions))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "New target"))
                ((symbol-function 'read-string) (lambda (&rest _) "New"))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
        (execute-kbd-macro "r"))
      (should (equal before gnosis-image--regions))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "New target"))
                ((symbol-function 'read-string) (lambda (&rest _) "New"))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (execute-kbd-macro "r"))
      (should (equal '("artery" "region-1") (mapcar (lambda (r) (alist-get 'id r)) gnosis-image--regions)))
      (should (equal (car before) (car gnosis-image--regions)))
      (should (equal (gnosis-image--region-rectangles (cadr before))
                     (gnosis-image--region-rectangles (cadr gnosis-image--regions)))))))

(ert-deftest gnosis-image-targets-prompt-cancel-and-owner-drift ()
  (dolist (command '(gnosis-image-rename-target gnosis-image-reassign-rectangle gnosis-image-delete-target))
    (dolist (fault '(quit mode selection mutation))
      (gnosis-test-image-targets--editor
        (let* ((before (copy-tree gnosis-image--regions))
               (prompt (lambda (&rest _)
                         (pcase fault
                           ('quit (signal 'quit nil))
                           ('mode (fundamental-mode))
                           ('selection (setq gnosis-image--selection "vein"))
                           ('mutation (setf (alist-get 'label (car gnosis-image--regions)) "External")))
                         (if (eq command 'gnosis-image-reassign-rectangle) "2: Vein" "New"))))
          (cl-letf (((symbol-function 'read-string) prompt)
                    ((symbol-function 'completing-read) prompt)
                    ((symbol-function 'y-or-n-p) prompt))
            (should (condition-case nil (progn (call-interactively command) nil) ((error quit) t))))
          (unless (memq fault '(mode mutation)) (should (equal before gnosis-image--regions))))))))

(ert-deftest gnosis-image-targets-native-keymap-edit-delete-and-cancel ()
  (gnosis-test-image--delete-cancel gnosis-test-image-targets--regions))

(ert-deftest gnosis-image-targets-save-alias-supplied-semantics ()
  "Omitted aliases are kept; an explicit nil clears them."
  (let (calls)
    (cl-letf (((symbol-function 'gnosis-add-thema--assert-common) #'ignore)
              ((symbol-function 'gnosis-add-thema--dispatch)
               (lambda (&rest args) (push args calls))))
      (gnosis-image--save "id" "basic" "q" nil '("a") "p" nil 0 nil)
      (gnosis-image--save "id" "basic" "q" nil '("a") "p" nil 0 nil nil)
      (gnosis-image--save "id" "basic" "q" nil '("a") "p" nil 0 nil '("alias")))
    (should (equal '(10 10 9) (mapcar #'length calls)))
    (should (equal '("alias") (nth 9 (car calls))))
    (should-not (nth 9 (cadr calls)))))

;;; Viewer ownership

(ert-deftest gnosis-image-selection-does-not-submit-and-occlusion-needs-reveal ()
  (with-temp-buffer
    (gnosis-image-mode)
    (setq gnosis-image--regions (copy-tree gnosis-test-image--regions)
          gnosis-image--purpose 'region gnosis-image--depth 0)
    (let ((exits 0) (checks 0))
      (setq gnosis-image--check (lambda () (cl-incf checks)))
      (cl-letf (((symbol-function 'recursion-depth) (lambda () 1))
                ((symbol-function 'exit-recursive-edit) (lambda () (cl-incf exits)))
                ((symbol-function 'gnosis-image--render) #'ignore)
                ((symbol-function 'gnosis-image--position) (lambda (_) '(0.7 . 0.3))))
        (should-error (gnosis-image-submit))
        (gnosis-image-select '(mouse-1 nil))
        (should (= exits 0))
        (should (equal gnosis-image--selection "right"))
        (gnosis-image-submit)
        (should (= exits 1))
        (setq gnosis-image--purpose 'occlusion gnosis-image--accepted nil)
        (gnosis-image-submit)
        (should gnosis-image--revealed)
        (should-not gnosis-image--accepted)
        (should (= exits 1))
        (gnosis-image-submit)
        (should (= exits 2))
        (should (= checks 4))))))

(ert-deftest gnosis-image-reassociation-retires-resize-and-commands ()
  (gnosis-test-with-db
    (save-window-excursion
      (with-temp-buffer
        (switch-to-buffer (current-buffer))
        (gnosis-image-mode)
        (setq gnosis-image--scene (gnosis-image-resolve
                                   (gnosis-image-import (gnosis-test-image--file)))
              gnosis-image--regions (copy-tree gnosis-test-image--regions)
              gnosis-image--purpose 'edit gnosis-image--selection "left")
        (let ((queued #'gnosis-image--render)
              (successor "Unrelated unsaved successor text"))
          (set-visited-file-name (expand-file-name "successor.txt" gnosis-dir) t)
          (should (eq major-mode 'gnosis-image-mode))
          (let ((inhibit-read-only t)) (erase-buffer) (insert successor))
          (cl-letf (((symbol-function 'svg-image) (lambda (&rest _) '(image :type svg)))
                    ((symbol-function 'insert-image) (lambda (&rest _) (insert "[image]"))))
            (dolist (detach '(nil t))
              (when detach (set-visited-file-name nil t))
              (dotimes (_ 2)
                (run-hooks 'window-configuration-change-hook)
                (funcall queued))
              (should (equal successor (buffer-string)))
              (should (buffer-modified-p))
              (dolist (command '(gnosis-image-next-rectangle gnosis-image-submit))
                (should-error (call-interactively command) :type 'user-error))
              (should-error (gnosis-image-select '(mouse-1 nil)) :type 'user-error)
              (gnosis-image-cancel)
              (should (equal successor (buffer-string)))))
          (set-buffer-modified-p nil))))))

(ert-deftest gnosis-image-reassociation-during-prompt-refuses-edit ()
  (gnosis-test-with-db
    (with-temp-buffer
      (gnosis-image-mode)
      (setq gnosis-image--regions (copy-tree gnosis-test-image--regions)
            gnosis-image--purpose 'edit gnosis-image--selection "left")
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _)
                   (set-visited-file-name (expand-file-name "successor.txt" gnosis-dir) t)
                   (set-visited-file-name nil t)
                   (let ((inhibit-read-only t)) (insert "Successor"))
                   "Changed")))
        (should-error (gnosis-image-rename-target) :type 'user-error))
      (should (equal gnosis-test-image--regions gnosis-image--regions))
      (should (equal "Successor" (buffer-string))))))

(ert-deftest gnosis-image-reassociation-input-cleanup-preserves-successor ()
  (dolist (detach '(nil t))
    (dolist (finish '(return quit))
      (gnosis-test-with-db
        (let ((scene (gnosis-image-resolve (gnosis-image-import (gnosis-test-image--file))))
              successor)
          (unwind-protect
              (cl-letf (((symbol-function 'gnosis-image--decode) #'ignore)
                        ((symbol-function 'image-type-available-p) (lambda (_) t))
                        ((symbol-function 'gnosis-image--render) #'ignore)
                        ((symbol-function 'recursive-edit)
                         (lambda ()
                           (setq successor (current-buffer))
                           (set-visited-file-name (expand-file-name "successor.txt" gnosis-dir) t)
                           (when detach (set-visited-file-name nil t))
                           (let ((inhibit-read-only t)) (erase-buffer) (insert "Keep my edits"))
                           (if (eq finish 'quit) (signal 'quit nil)
                             (setq gnosis-image--accepted t)))))
                (should (condition-case nil (progn (gnosis-image-input scene 'edit) nil)
                          ((error quit) t)))
                (should (buffer-live-p successor))
                (with-current-buffer successor
                  (should (equal "Keep my edits" (buffer-string)))
                  (should (buffer-modified-p))
                  ;; Retained q cannot abort a later unrelated input at the
                  ;; same depth after the original input has unwound.
                  (cl-letf (((symbol-function 'recursion-depth) (lambda () 1))
                            ((symbol-function 'abort-recursive-edit)
                             (lambda () (ert-fail "Aborted successor input"))))
                    (call-interactively (key-binding (kbd "q"))))))
            (when (buffer-live-p successor)
              (with-current-buffer successor (setq gnosis-image--depth nil) (set-buffer-modified-p nil))
              (kill-buffer successor))))))))

(ert-deftest gnosis-image-reassociation-nested-input-remains-cancellable ()
  (gnosis-test-with-db
    (with-temp-buffer
      (gnosis-image-mode)
      (setq gnosis-image--purpose 'edit gnosis-image--depth 0)
      (let ((aborts 0))
        ;; Association inside nested input must not abort that inner reader.
        (cl-letf (((symbol-function 'recursion-depth) (lambda () 2))
                  ((symbol-function 'abort-recursive-edit) (lambda () (cl-incf aborts))))
          (set-visited-file-name (expand-file-name "successor.txt" gnosis-dir) t)
          (should (= aborts 0)))
        ;; Once that reader returns, q can still leave the original input;
        ;; the input's cleanup, not this command, owns buffer destruction.
        (cl-letf (((symbol-function 'recursion-depth) (lambda () 1))
                  ((symbol-function 'abort-recursive-edit) (lambda () (cl-incf aborts))))
          (call-interactively (key-binding (kbd "q")))
          (should (= aborts 1)))))))

(ert-deftest gnosis-image-creation-unwind ()
  "Early error and quit destroy the untouched viewer and restore windows."
  (dolist (boundary '(pop windows))
    (dolist (failure '(error quit))
      (save-window-excursion
        (let ((origin (current-buffer))
              (configuration (current-window-configuration))
              viewer caught rendered entered)
          (unwind-protect
              (let ((buffer-list-update-hook
                     (list (lambda ()
                             (when (and (not viewer)
                                        (string-prefix-p "*Gnosis Image*" (buffer-name)))
                               (setq viewer (current-buffer))
                               (when (eq boundary 'pop) (signal failure '("Early exit")))))))
                    (checks 0))
                (cl-letf (((symbol-function 'gnosis-image--decode) #'ignore)
                          ((symbol-function 'image-type-available-p) (lambda (_) t))
                          ((symbol-function 'gnosis-image--render) (lambda () (setq rendered t)))
                          ((symbol-function 'recursive-edit) (lambda () (setq entered t))))
                  (condition-case err
                      (gnosis-image-input
                       nil 'edit nil
                       (lambda ()
                         (when (and (eq boundary 'windows) (= (cl-incf checks) 3))
                           (signal failure '("Early exit")))))
                    ((error quit) (setq caught err))))
                (should (equal caught (list failure "Early exit")))
                (should viewer)
                (should-not (buffer-live-p viewer))
                (should-not rendered)
                (should-not entered)
                (should (eq origin (current-buffer)))
                (should (compare-window-configurations configuration (current-window-configuration))))
            (when (buffer-live-p viewer) (kill-buffer viewer))))))))

(ert-deftest gnosis-image-creation-preserves-successor ()
  "Never initialize or destroy a repurposed buffer, even if it is empty again."
  (dolist (mutation '(text text-roundtrip mode mode-roundtrip file detach))
    (save-window-excursion
      (let (viewer rendered entered contents mode file tick map)
        (unwind-protect
            (let ((buffer-list-update-hook
                   (list (lambda ()
                           (when (and (not viewer)
                                      (string-prefix-p "*Gnosis Image*" (buffer-name)))
                             (setq viewer (current-buffer))
                             (pcase mutation
                               ((or 'text 'text-roundtrip)
                                (insert "Successor text")
                                (when (eq mutation 'text-roundtrip) (erase-buffer)))
                               ((or 'mode 'mode-roundtrip)
                                (text-mode)
                                (when (eq mutation 'mode-roundtrip) (fundamental-mode)))
                               ((or 'file 'detach)
                                (set-visited-file-name
                                 (make-temp-name (expand-file-name "gnosis-image-successor-" temporary-file-directory)) t)
                                (when (eq mutation 'detach) (set-visited-file-name nil t))))
                             (setq contents (buffer-string) mode major-mode file buffer-file-name
                                   tick (buffer-modified-tick) map (current-local-map)))))))
              (cl-letf (((symbol-function 'gnosis-image--decode) #'ignore)
                        ((symbol-function 'image-type-available-p) (lambda (_) t))
                        ((symbol-function 'gnosis-image--render) (lambda () (setq rendered t)))
                        ((symbol-function 'recursive-edit) (lambda () (setq entered t))))
                (should-error (gnosis-image-input nil 'edit) :type 'user-error))
              (should-not rendered)
              (should-not entered)
              (should (buffer-live-p viewer))
              (with-current-buffer viewer
                (should (equal contents (buffer-string)))
                (should (eq mode major-mode))
                (should (equal file buffer-file-name))
                (should (= tick (buffer-modified-tick)))
                (should (eq map (current-local-map)))))
          (when (buffer-live-p viewer)
            (with-current-buffer viewer (set-buffer-modified-p nil))
            (kill-buffer viewer)))))))

(provide 'gnosis-test-image-targets)
;;; gnosis-test-image-targets.el ends here
