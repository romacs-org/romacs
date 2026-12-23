;;; gnosis-test-image.el --- Managed image journeys -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Resources, content, display and review.  Graphical decoding is a separate gate.
;;; Code:
(require 'ert)
(require 'gnosis-image-test-support)
(require 'gnosis-review)
(require 'gnosis-export-import)

;;; Resources

(defun gnosis-test-image--bytes (file bytes)
  "Write literal BYTES to FILE and return it."
  (let ((coding-system-for-write 'no-conversion))
    (write-region bytes nil file nil 'silent))
  file)

(defun gnosis-test-image--read (file)
  "Return the literal bytes of FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(ert-deftest gnosis-image-import-keeps-pixels-provenance-and-geometry ()
  (gnosis-test-with-db
   (let* ((file (gnosis-test-image--file))
          (bytes (gnosis-test-image--read file))
          (legacy '(((id . "old") (label . "Old") (rect . (0.0 0.0 0.5 0.5)))))
          (mixed (append legacy gnosis-test-image-targets--regions))
          (input (copy-tree mixed))
          old old-scene new scene)
     ;; The manifest is stored whatever the caller's printing settings are.
     (let ((json-encoding-separator ";") (json-encoding-pretty-print t)
           (print-length 1) (print-level 1))
       (setq old (gnosis-image-import file legacy "Atlas" "CC0")
             old-scene (gnosis-image-resolve old)
             new (gnosis-image-import file mixed "Atlas" "CC0")
             scene (gnosis-image-resolve new "artery")))
     (should (equal old (gnosis-image-import file legacy "Atlas" "CC0")))
     (should (equal input mixed))
     (delete-file file)
     ;; Adding a revision never rewrites the old one.
     (should (equal old-scene (gnosis-image-resolve old)))
     (should-error (gnosis-image-resolve old "artery"))
     (should (equal (list 1 legacy) (list (alist-get 'version old-scene)
                                          (alist-get 'regions old-scene))))
     (should (equal '(2 8 6 "Atlas" "CC0")
                    (mapcar (lambda (key) (alist-get key scene))
                            '(version width height source attribution))))
     ;; One plural target makes every target plural, keeping each rectangle.
     (should (equal '(("old" (0.0 0.0 0.5 0.5))
                      ("artery" (0.1 0.1 0.2 0.1) (0.6 0.6 0.2 0.1))
                      ("vein" (0.1 0.3 0.2 0.1)))
                    (mapcar (lambda (r) (cons (alist-get 'id r) (alist-get 'rects r)))
                            (alist-get 'regions scene))))
     (should (equal bytes (gnosis-test-image--read (alist-get 'path scene))))
     ;; Paths come from the verified revision, never from the manifest.
     (let* ((outside (gnosis-test-image--file))
            (manifest (with-temp-buffer
                        (insert-file-contents
                         (expand-file-name "image.json" (alist-get 'directory old-scene)))
                        (json-parse-buffer :object-type 'alist)))
            (revision (gnosis-assets-import
                       gnosis-dir '("original.png")
                       (list (cons "image.json"
                                   (json-encode (append `((path . ,outside)
                                                          (directory . "/not-managed"))
                                                        manifest))))))
            (crafted (gnosis-image-resolve (concat revision "/image.json"))))
       (should (equal (expand-file-name revision (gnosis-assets-root))
                      (alist-get 'directory crafted)))
       (should (equal (expand-file-name "original.png" (alist-get 'directory crafted))
                      (alist-get 'path crafted)))))))

(defun gnosis-test-image--png (width height depth color)
  "Return a PNG header of WIDTH by HEIGHT with bit DEPTH and COLOR type."
  (let ((u32 (lambda (n) (unibyte-string (logand (ash n -24) 255) (logand (ash n -16) 255)
                                         (logand (ash n -8) 255) (logand n 255)))))
    (concat (unibyte-string 137) "PNG\r\n" (unibyte-string 26) "\n"
            (funcall u32 13) "IHDR" (funcall u32 width) (funcall u32 height)
            (unibyte-string depth color 0 0 0) (funcall u32 0))))

(ert-deftest gnosis-image-headers-accept-standard-rasters-and-bound-size ()
  (gnosis-test-with-db
   (let ((file (expand-file-name "header.png" gnosis-dir)))
     (pcase-dolist (`(,color . ,depths) '((0 1 2 4 8 16) (2 8 16) (3 1 2 4 8)
                                         (4 8 16) (6 8 16)))
       (dolist (depth depths)
         (gnosis-test-image--bytes file (gnosis-test-image--png 8 6 depth color))
         (should (equal (list color depth 8 6 'png)
                        (append (list color depth) (gnosis-image--dimensions file))))))
     (pcase-dolist (`(,row ,bytes)
                    `(("not an image" "not pixels")
                      ("zero width" ,(gnosis-test-image--png 0 6 8 2))
                      ("axis" ,(gnosis-test-image--png 16385 1 8 2))
                      ("pixel count" ,(gnosis-test-image--png 8000 8000 8 2))
                      ("depth for colour" ,(gnosis-test-image--png 8 6 4 2))
                      ("truncated" ,(substring (gnosis-test-image--png 8 6 8 2) 0 24))))
       (gnosis-test-image--bytes file bytes)
       (should (eq row (condition-case nil (progn (gnosis-image--dimensions file) nil)
                         (user-error row))))))
   (let ((jpeg (gnosis-test-image--bytes
                (expand-file-name "gray.jpg" gnosis-dir)
                (base64-decode-string "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAAGAAgBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAB//EABsQAAAHAQAAAAAAAAAAAAAAAAABBQcZU5PS/9oACAEBAAA/ACmWx0K1HUuh/9k="))))
     (should (equal '(8 6 jpeg) (gnosis-image--dimensions jpeg)))
     (let ((scene (gnosis-image-resolve (gnosis-image-import jpeg))))
       (should (equal 8 (alist-get 'width scene)))
       ;; Headless, a JPEG imports but cannot be decoded; say so.
       (when noninteractive
         (should-error (gnosis-image--decode scene) :type 'user-error))))))

(ert-deftest gnosis-image-invalid-regions-publish-nothing ()
  (gnosis-test-with-db
   (let ((file (gnosis-test-image--file))
         (region (lambda (&rest entries)
                   (list (append entries '((id . "r") (label . "Region")))))))
     (pcase-dolist
         (`(,row ,regions)
          `(("zero width" ,(funcall region '(rect 0 0 0 1)))
            ("negative origin" ,(funcall region '(rect -0.1 0 1 1)))
            ("right edge" ,(funcall region '(rect 0.5 0 0.8 1)))
            ("bottom edge" ,(funcall region '(rect 0 0.5 1 0.8)))
            ("three numbers" ,(funcall region '(rect 0 0 1)))
            ("not a number" ,(funcall region '(rect 0 0 0.0e+NaN 1)))
            ("no geometry" ,(funcall region))
            ("empty rects" ,(funcall region '(rects)))
            ("rect and rects" ,(funcall region '(rect 0 0 1 1) '(rects (0 0 1 1))))
            ("rects twice" ,(funcall region '(rects (0 0 1 1)) '(rects (0 0 1 1))))
            ("256 rectangles" ,(funcall region (cons 'rects (make-list 256 '(0 0 1 1)))))
            ("duplicate target" ,(append gnosis-test-image--regions gnosis-test-image--regions))
            ("blank label" (((id . "r") (label . "  ") (rect 0 0 1 1))))
            ("unsafe id" (((id . "r r") (label . "Region") (rect 0 0 1 1))))
            ("manifest over 128 KiB"
             ,(cl-loop for n below 255 collect
                       `((id . ,(format "r%d" n)) (label . ,(make-string 200 #x1f600))
                         (rects . ((0 0 1 1))))))))
       (should (eq row (condition-case nil (progn (gnosis-image-import file regions) nil)
                         (user-error row)))))
     (should-not (file-exists-p (gnosis-assets-root))))))

(ert-deftest gnosis-image-resolve-refuses-anything-but-the-published-bytes ()
  (gnosis-test-with-db
   (let* ((file (gnosis-test-image--file))
          (reference (gnosis-image-import file gnosis-test-image--regions))
          (scene (gnosis-image-resolve reference))
          (manifest (expand-file-name "image.json" (alist-get 'directory scene)))
          ;; A different, valid 8 by 6 image: only the digest tells them apart.
          (other (base64-decode-string
                  "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAGCAIAAABxZ0isAAAADElEQVR4nGNgGIwAAACWAAGzNRKNAAAAAElFTkSuQmCC")))
     (should-error (gnosis-image-resolve reference "unknown") :type 'user-error)
     (should-error (gnosis-image-resolve "../image.json") :type 'user-error)
     ;; A manifest whose version, size or metadata contradict its contents.
     (pcase-dolist (`(,key . ,value) '((version . 2) (width . 9) (source . 7)))
       (let* ((parsed (with-temp-buffer (insert-file-contents manifest)
                                        (json-parse-buffer :object-type 'alist)))
              (_ (setf (alist-get key parsed) value))
              (revision (gnosis-assets-import gnosis-dir '("original.png")
                                              (list (cons "image.json" (json-encode parsed))))))
         (should (eq key (condition-case nil
                             (progn (gnosis-image-resolve (concat revision "/image.json")) nil)
                           (user-error key))))))
     (dolist (path (list manifest (alist-get 'path scene)))
       (let ((bytes (gnosis-test-image--read path)))
         (gnosis-test-image--bytes path (if (equal path manifest) (concat bytes " ") other))
         (should-error (gnosis-image-resolve reference) :type 'user-error)
         ;; Importing again never repairs or overwrites an immutable revision.
         (should-error (gnosis-image-import file gnosis-test-image--regions) :type 'user-error)
         (gnosis-test-image--bytes path bytes)
         (should (gnosis-image-resolve reference)))))))

;;; Content

(ert-deftest gnosis-image-reference-syntax-and-legacy ()
  (let ((reference (concat (make-string 64 ?a) "/image.json")))
    (should (equal (list reference reference)
                   (gnosis-image-references
                    (format "[[gnosis-image:%s]] text [[gnosis-image:%s][Caption]]" reference reference))))
    (should-not (gnosis-image-references "[[file:/tmp/legacy.png]]"))
    (dolist (text '("gnosis-image:broken" "[[gnosis-image:broken]" "[[gnosis-image:bad\n]]"))
      (should-error (gnosis-image-references text)))))

(ert-deftest gnosis-image-missing-inline-blocks-insertion ()
  (gnosis-test-with-db
   (let ((link (concat "[[gnosis-image:" (make-string 64 ?a) "/image.json]]")))
     (dolist (fields (list (list link nil '("a") "")
                           (list "q" (list link) '("a") "")
                           (list "q" nil (list link) "")
                           (list "q" nil '("a") link)))
       (should-error (apply #'gnosis-add-thema-fields
                            (append (list "basic") fields (list nil 0 nil)))))
     (should-not (gnosis-select 'id 'themata)))))

(ert-deftest gnosis-image-corrupt-resource-and-target-refuse-update ()
  (gnosis-test-with-db
   (let* ((id (gnosis-test-image--add))
          (reference (car (gnosis-get 'hypothesis 'themata `(= id ,id))))
          (scene (gnosis-image-resolve reference))
          (before (gnosis-select '* 'themata)))
     (with-temp-file (alist-get 'path scene) (insert "broken"))
     (should-error (gnosis-update-thema id "new" (list reference) '("left") "" nil nil))
     (should (equal before (gnosis-select '* 'themata))))))

(ert-deftest gnosis-image-content-exchange-refuses-every-field ()
  (gnosis-test-with-db
   (let* ((id (gnosis-test-image--add)) (destination (expand-file-name "export.db" gnosis-dir)))
     (should-error (gnosis-export-db destination nil nil t))
     (should-not (file-exists-p destination))
     (gnosis-update 'themata '(= type "basic") `(= id ,id))
     (gnosis-sqlite-execute gnosis-db "UPDATE themata SET hypothesis = ? WHERE id = ?" (list '("hint") id))
     (let ((link "[[gnosis-image:broken]]"))
       (dolist (field '(keimenon hypothesis answer))
         (let ((before (gnosis-get field 'themata `(= id ,id))))
           (gnosis-sqlite-execute gnosis-db (format "UPDATE themata SET %s = ? WHERE id = ?" field)
                                  (list (if (eq field 'keimenon) link (list link)) id))
           (should-error (gnosis-export-db destination nil nil t))
           (should-error (gnosis-import--format-version-in-db gnosis-db "main"))
           (gnosis-sqlite-execute gnosis-db (format "UPDATE themata SET %s = ? WHERE id = ?" field) (list before id))))
       (dolist (field '(parathema review-image))
         (gnosis-update 'extras `(= ,field ,link) `(= id ,id))
         (should-error (gnosis-export-db destination nil nil t))
         (should-error (gnosis-import--format-version-in-db gnosis-db "main"))
         (gnosis-update 'extras `(= ,field "") `(= id ,id)))))))

(ert-deftest gnosis-image-org-export-refuses-unrepresentable-tags ()
  "Keep retained tag identities and media intact when Org cannot encode them."
  (gnosis-test-with-db
   (let* ((id (gnosis-test-image--add "image-occlusion"))
          (reference (car (gnosis-get 'hypothesis 'themata `(= id ,id))))
          (scene (gnosis-image-resolve reference "left"))
          (before (gnosis-select '* 'themata)))
     ;; Domain tags remain unrestricted; only native Org rendering refuses.
     (gnosis-modify-thema-tags (list id) '("image-test") '("image_test"))
     (with-temp-buffer
       (org-mode)
       (insert "Existing export text\n")
       (let ((text (buffer-string)))
         (should-error (gnosis-export--insert-themata (list id))
                       :type 'user-error)
         (should (equal text (buffer-string)))))
     (gnosis-sqlite-close gnosis-db)
     (setq gnosis-db (gnosis-db--open gnosis-dir))
     (should (equal (gnosis-get-tags-for-ids (list id)) '("image-test")))
     (should (equal before (gnosis-select '* 'themata)))
     (should (equal scene (gnosis-image-resolve reference "left"))))))

(ert-deftest gnosis-image-inline-fields-command-codec-roundtrip ()
  (gnosis-test-with-db
   (save-window-excursion
     (let ((reference (gnosis-image-import (gnosis-test-image--file)))
           (gnosis-save-hook nil))
       (unwind-protect
           (progn
             (gnosis-add-thema "basic" "Question" "Hint" "Answer" "Explanation")
             (let ((draft (buffer-string)))
               (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) (signal 'quit nil))))
                 (should (eq 'quit (condition-case nil (gnosis-image-attach) (quit 'quit)))))
               (should (equal draft (buffer-string))))
             (dolist (heading '("Keimenon" "Hypothesis" "Answer" "Parathema"))
               (goto-char (point-min))
               (search-forward (downcase (concat "** " heading)))
               (forward-line)
               (end-of-line)
               (insert " ")
               (cl-letf (((symbol-function 'gnosis-image--read-resource)
                          (lambda (&rest _) reference)))
                 (execute-kbd-macro (kbd "C-c C-a"))))
             (let ((fields (gnosis-export-parse-themata)))
               (should (= 4 (length (gnosis-image-references fields))))
               (execute-kbd-macro (kbd "C-c C-c"))
               (let ((id (car (gnosis-select 'id 'themata nil t))))
                 (gnosis-edit-thema id)
                 (let ((saved (gnosis-export-parse-themata)))
                   (should (equal (cddar fields) (cddar saved)))
                   (should (= 4 (length (gnosis-image-references saved))))))))
         (dolist (name '("*Gnosis NEW*" "*Gnosis Edit*"))
           (when (get-buffer name) (kill-buffer name))))))))

(ert-deftest gnosis-image-author-save-reopen-and-edit ()
  (gnosis-test-with-db
   (save-window-excursion
     (let ((gnosis-save-hook nil) (file (gnosis-test-image--file)))
       (unwind-protect
           (progn
             (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) file))
                       ((symbol-function 'read-string) (lambda (&rest _) ""))
                       ((symbol-function 'gnosis-image-edit-regions)
                        (lambda (_) (copy-tree gnosis-test-image--regions)))
                       ((symbol-function 'completing-read) (lambda (_ choices &rest _) (caar choices))))
               (gnosis-add-image-thema "image-region"))
             (insert "Identify the left region")
             (should (eq (key-binding (kbd "C-c C-a")) #'gnosis-image-attach))
             (call-interactively (key-binding (kbd "C-c C-c")))
             (let* ((id (car (gnosis-select 'id 'themata nil t)))
                    (before (gnosis-select '* 'themata)))
               (gnosis-sqlite-close gnosis-db)
               (setq gnosis-db (gnosis-db--open gnosis-dir))
               (gnosis-edit-thema id)
               (should (string-match-p "Image resource" (buffer-string)))
               (call-interactively (key-binding (kbd "C-c C-c")))
               (should (equal before (gnosis-select '* 'themata)))))
         (dolist (name '("*Gnosis NEW*" "*Gnosis Edit*"))
           (when (get-buffer name) (kill-buffer name))))))))

(ert-deftest gnosis-image-occlusion-native-author-save-reopen ()
  (gnosis-test-image--author-roundtrip gnosis-test-image-targets--regions "hide-all"))

(ert-deftest gnosis-image-occlusion-legacy-edit-save-and-org-export ()
  (gnosis-test-image--legacy-roundtrip gnosis-test-image--regions))

(ert-deftest gnosis-image-format-values-and-owned-refresh ()
  (gnosis-test-with-db
   (save-window-excursion
     (let* ((reference (gnosis-image-import (gnosis-test-image--file)))
            (text (propertize (format "Q [[gnosis-image:%s][Caption]] Z" reference)
                              'read-only t 'face 'bold))
            (before (copy-sequence text))
            (image '(image :type png :file "fixture"))
            (buffer (gnosis-review--setup-buffer nil))
            (width 500))
       (unwind-protect
           (cl-letf (((symbol-function 'gnosis-image--decode) (lambda (_) image))
                     ((symbol-function 'window-body-width) (lambda (&rest _) width)))
             (with-temp-buffer
               (insert "Unrelated draft")
               (let ((snapshot (buffer-string)))
                 (gnosis-image-format-string text)
                 (should (equal snapshot (buffer-string))))
               (should-not (memq #'gnosis-image-refresh window-configuration-change-hook)))
             (switch-to-buffer buffer)
             (insert (gnosis-image-format-string text))
             (goto-char (point-max))
             (set-buffer-modified-p nil)
             (let ((content (buffer-substring-no-properties (point-min) (point-max)))
                   (position (point)))
               (setq width 750)
               (run-hooks 'window-configuration-change-hook)
               (should (memq #'gnosis-image-refresh window-configuration-change-hook))
               (should (= 718 (plist-get (cdr (get-text-property 3 'display)) :max-width)))
               (should (equal content (buffer-substring-no-properties (point-min) (point-max))))
               (should (= position (point)))
               (should-not (buffer-modified-p)))
             (should (equal-including-properties text before))
             (should (equal image '(image :type png :file "fixture"))))
         (kill-buffer buffer))))))

(ert-deftest gnosis-image-display-callers-preserve-boundary-images ()
  (gnosis-test-with-db
   (let* ((reference (gnosis-image-import (gnosis-test-image--file)))
          (link (format "[[gnosis-image:%s]]" reference))
          (buffer (gnosis-review--setup-buffer nil)))
     (unwind-protect
         (with-current-buffer buffer
           (dolist (center '(nil t))
             (setq-local gnosis-center-content center)
             (dolist (text (list link
                                (concat link " [[https://example.org][Caption]] " link "\n" link " Text")
                                (concat "Text " (make-string 100 ?x) " " link)))
               (dolist (display '(gnosis-display-keimenon gnosis-display-hint
                                 gnosis-display-parathema gnosis-display-basic-answer))
                 (erase-buffer)
                 (let ((original (propertize text 'help-echo "Retained text"))
                       (expected (length (gnosis-image-references text))))
                   (cl-letf (((symbol-function 'gnosis-image--decode)
                              (lambda (_) '(image :type png :file "fixture"))))
                     (if (eq display 'gnosis-display-basic-answer)
                         (funcall display original t "")
                       (funcall display original)))
                   (should (equal text (substring-no-properties original)))
                   (let ((positions
                          (cl-loop for pos from (point-min) below (point-max)
                                   when (get-text-property pos 'gnosis-image-reference)
                                   collect pos)))
                     (should (= expected (length positions)))
                     (dolist (pos positions)
                       (should (equal reference (get-text-property pos 'gnosis-image-reference)))
                       (should (eq 'image (car (get-text-property pos 'display))))))
                   (when (string-match-p "Text" text)
                     (goto-char (point-min))
                     (search-forward "Text")
                     (should (equal "Retained text" (get-text-property (1- (point)) 'help-echo)))))))))
       (kill-buffer buffer)))))

;;; Masks

(ert-deftest gnosis-image-svg-hides-exactly-what-the-purpose-allows ()
  (gnosis-test-with-db
   (let* ((regions (append gnosis-test-image-targets--regions
                           '(((id . "over") (label . "Secret") (rect . (0.0 0.0 1.0 1.0))))))
          (scene (gnosis-image-resolve (gnosis-image-import (gnosis-test-image--file) regions)))
          (before (copy-tree regions)))
     ;; (PURPOSE TARGET SELECTION REVEALED POLICY MASKS OUTLINES TEXTS)
     (pcase-dolist
         (`(,purpose ,target ,selection ,revealed ,policy ,masks ,outlines ,texts)
          '((occlusion "artery" nil nil "hide-target" 2 2 ("?" "?"))
            (occlusion "artery" nil nil "hide-all" 4 2 ("?" "?"))
            (occlusion "artery" "vein" t "hide-all" 0 0 nil)
            (region "artery" "vein" nil nil 0 1 nil)
            (edit nil "vein" nil nil 0 4 ("Artery" "Artery" "Vein" "Secret"))))
       (let* ((svg (gnosis-image--svg scene regions 800 600 purpose target selection
                                      revealed policy))
              (rects (dom-by-tag svg 'rect))
              (filled (seq-remove (lambda (r) (equal (dom-attr r 'fill) "none")) rects))
              (row (list purpose policy)))
         (should (equal (list row masks outlines texts)
                        (list row (length filled) (- (length rects) (length filled))
                              (mapcar #'gnosis-test-image-targets--text
                                      (dom-by-tag svg 'text)))))
         (dolist (mask filled)
           (should (equal (list (gnosis-image--color 'gnosis-image-mask 'background) 1)
                          (list (dom-attr mask 'fill) (dom-attr mask 'fill-opacity)))))
         (when (equal policy "hide-target")
           (should (equal '(160.0 160.0) (mapcar (lambda (m) (dom-attr m 'width)) filled))))))
     (should (equal before regions))
     (pcase-dolist (`(,point . ,hit) '(((0.7 . 0.65) . ("artery" . 1))
                                       ((0.95 . 0.95) . ("over" . 0))))
       (should (equal hit (gnosis-image--hit-rectangle regions point))))
     (should-not (gnosis-image--hit gnosis-test-image--regions '(0.45 . 0.9))))))

(ert-deftest gnosis-image-mask-colours-follow-the-theme ()
  "A mask without colours of its own is the theme's foreground, its cue
text the theme's background; a face's own colour wins."
  (cl-letf (((symbol-function 'face-attribute) (lambda (&rest _) 'unspecified))
            ((symbol-function 'face-foreground) (lambda (&rest _) "#eeeeee"))
            ((symbol-function 'face-background) (lambda (&rest _) "#111111")))
    (should (equal (gnosis-image--color 'gnosis-image-mask 'background) "#eeeeee"))
    (should (equal (gnosis-image--color 'gnosis-image-mask 'foreground) "#111111")))
  (cl-letf (((symbol-function 'face-attribute) (lambda (&rest _) "unspecified-fg"))
            ((symbol-function 'face-foreground) (lambda (&rest _) nil))
            ((symbol-function 'face-background) (lambda (&rest _) nil)))
    (should (equal (gnosis-image--color 'gnosis-image-mask 'background) "black"))
    (should (equal (gnosis-image--color 'gnosis-image-mask 'foreground) "white")))
  (cl-letf (((symbol-function 'face-attribute) (lambda (&rest _) "#336699")))
    (should (equal (gnosis-image--color 'gnosis-image-selected 'foreground) "#336699"))))

(ert-deftest gnosis-image-refresh-keeps-each-mask-policy-and-draft ()
  (gnosis-test-with-db
   (let ((scene (gnosis-image-resolve (gnosis-image-import
                                       (gnosis-test-image--file)
                                       gnosis-test-image-targets--regions))))
     (save-window-excursion
       (with-temp-buffer
         (switch-to-buffer (current-buffer))
         (cl-letf (((symbol-function 'gnosis-image--decode) #'ignore)
                   ((symbol-function 'image-type-available-p) (lambda (_) t))
                   ((symbol-function 'svg-image) (lambda (svg &rest _) (list 'image :data svg))))
           (insert (gnosis-image-mask scene "artery" nil))
           (insert (gnosis-image-mask scene "artery" nil nil "hide-all"))
           (insert (gnosis-image-mask scene "artery" t nil "hide-all"))
           (goto-char (point-max))
           (set-buffer-modified-p nil)
           (let ((point (point)) (text (buffer-substring-no-properties (point-min) (point-max))))
             (gnosis-image-refresh)
             (cl-loop for pos from 1 to 3 for count in '(4 5 0) do
                      (should (= count (length (dom-by-tag
                                                (plist-get (cdr (get-text-property pos 'display)) :data)
                                                'rect)))))
             (should (equal (list point text nil)
                            (list (point) (buffer-substring-no-properties (point-min) (point-max))
                                  (buffer-modified-p))))))))))) 

;;; Review

(ert-deftest gnosis-image-all-content-preflight-before-input ()
  (gnosis-test-with-db
   (let* ((reference (gnosis-image-import (gnosis-test-image--file)))
          (link (format "[[gnosis-image:%s]]" reference))
          (id (gnosis-generate-id)))
     (gnosis-add-thema-fields "basic" "Q" '("H") '("A") "P" nil 0 nil nil id)
     (let ((buffer (gnosis-review--setup-buffer (list id))))
       (unwind-protect
           (with-current-buffer buffer
             (dolist (field '(keimenon hypothesis answer parathema review-image))
               (let* ((table (if (memq field '(parathema review-image)) 'extras 'themata))
                      (old (gnosis-get field table `(= id ,id)))
                      (value (if (memq field '(hypothesis answer)) (list link) link)))
                 (gnosis-update table `(= ,field ,value) `(= id ,id))
                 (cl-letf (((symbol-function 'gnosis-image--decode)
                            (lambda (_) (user-error "Corrupt native pixels")))
                           ((symbol-function 'gnosis-review-basic)
                            (lambda (_) (ert-fail "Input ran before image preflight"))))
                   (should-error (gnosis-review--display-thema id) :type 'user-error))
                 (should-not (gnosis-select '* 'review-events))
                 (gnosis-update table `(= ,field ,old) `(= id ,id)))))
         (kill-buffer buffer))))))

(ert-deftest gnosis-image-mixed-case-normal-due-and-practice ()
  (dolist (type '("Image-region" "Image-occlusion"))
    (dolist (mode '(due practice))
      (gnosis-test-with-db
       (let* ((id (gnosis-test-image--add (downcase type)))
              (reference (gnosis-get 'hypothesis 'themata `(= id ,id))))
         (gnosis-update-thema id "Question" reference '("left") "Explanation" nil nil type)
         (should (equal type (gnosis-get 'type 'themata `(= id ,id))))
         (let ((buffer (gnosis-review--setup-buffer (list id) mode))
               (before (gnosis-select '* 'scheduler-state)))
           (unwind-protect
               (with-current-buffer buffer
                 (setf (gnosis-review-state-persistent-p gnosis-review--state) t
                       (gnosis-review-state-policy gnosis-review--state) (gnosis-review-practice-policy))
                 (gnosis-review--save-session gnosis-review--state)
                 (cl-letf (((symbol-function 'gnosis-image-input)
                            (lambda (scene purpose target check)
                              (should (eq purpose (if (equal type "Image-region") 'region 'occlusion)))
                              (should (equal target "left"))
                              (should (alist-get 'path scene))
                              (funcall check)
                              (should-not (gnosis-select '* 'review-events))
                              (should-not (gnosis-select '* 'practice-events))
                              (list gnosis-test-image--regions "left")))
                           ((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "No self-report")))
                       ((symbol-function 'gnosis-image--decode) (lambda (_) '(image :type png)))
                       ((symbol-function 'svg-image) (lambda (&rest _) '(image :type svg)))
                       ((symbol-function 'image-type-available-p) (lambda (_) t))
                       ((symbol-function 'gnosis--read-string-with-input-method)
                        (lambda (_ answer) (should (equal answer "Left region")) "Left region")))
                   (pcase-let ((`(,actual (,success . ,result)) (gnosis-review--display-thema id)))
                     (should (equal type actual))
                     (should success)
                     (should (plist-get result :image))
                     (gnosis-review--image-check id (plist-get result :image))
                     (should-not (gnosis-select '* 'review-events))
                     (should-not (gnosis-select '* 'practice-events))
                     (gnosis-review-result id success result)
                     (gnosis-review-result id success result)
                     (should (= 1 (gnosis-review-state-reviewed gnosis-review--state)))
                     (if (eq mode 'practice)
                         (progn
                           (should (equal before (gnosis-select '* 'scheduler-state)))
                           (should-not (gnosis-select '* 'review-events))
                           (should (= 1 (length (gnosis-select '* 'practice-events)))))
                       (should (= 1 (length (gnosis-select '* 'review-events))))
                       (let ((slot (gnosis-review-state-undo gnosis-review--state)))
                         (setq gnosis-review--state
                               (gnosis-review-undo (plist-get slot :event-id)
                                                   (plist-get slot :correction-id)))
                         (should (equal (list id) (gnosis-review-state-remaining gnosis-review--state)))
                         (should-error (gnosis-review--write-result id success result)))))))
             (kill-buffer buffer))))))))

(ert-deftest gnosis-image-wrong-selection-feedback-shows-label-not-id ()
  (gnosis-test-with-db
   (let* ((id (gnosis-test-image--add))
          (buffer (gnosis-review--setup-buffer (list id))))
     (unwind-protect
         (with-current-buffer buffer
           (cl-letf (((symbol-function 'gnosis-image-input)
                      (lambda (_scene _purpose _target check)
                        (funcall check)
                        (should-not (string-match-p "Right region" (buffer-string)))
                        (should-not (gnosis-select '* 'review-events))
                        (list gnosis-test-image--regions "right"))))
             (pcase-let ((`(,_ (,success . ,result)) (gnosis-review--display-thema id)))
               (should-not success)
               (should (string-match-p "Answer: Left region" (buffer-string)))
               (should (string-match-p "Your answer: Right region" (buffer-string)))
               (should-not (string-match-p "Your answer: right[ \t]*$" (buffer-string)))
               (should (equal '("left") (gnosis-get 'answer 'themata `(= id ,id))))
               (should-not (gnosis-select '* 'review-events))
               (gnosis-review-result id success result)
               (should (= 1 (length (gnosis-select '* 'review-events)))))))
       (kill-buffer buffer)))))

(ert-deftest gnosis-image-cancelled-input-and-submit-drift-never-grade ()
  (dolist (condition '(quit drift))
    (gnosis-test-with-db
     (let* ((id (gnosis-test-image--add)) (buffer (gnosis-review--setup-buffer (list id))))
       (unwind-protect
           (with-current-buffer buffer
             (cl-letf (((symbol-function 'gnosis-image-input)
                        (lambda (_scene _purpose _target check)
                          (if (eq condition 'quit) (signal 'quit nil)
                            (gnosis-update 'extras '(= parathema "Changed") `(= id ,id))
                            (funcall check)))))
               (should (condition-case nil (progn (gnosis-review--display-thema id) nil)
                         ((error quit) t))))
             (should-not (gnosis-select '* 'review-events)))
         (kill-buffer buffer))))))

(ert-deftest gnosis-image-occlusion-typed-inline-fields-and-legacy ()
  (dolist (correct '(nil t))
      (gnosis-test-with-db
       (let* ((id (gnosis-test-image--add "image-occlusion"))
              (reference (car (gnosis-get 'hypothesis 'themata `(= id ,id))))
              (answer "Editable anatomy")
              (text (if correct (upcase answer) "unrelated"))
              (buffer (gnosis-review--setup-buffer (list id))))
         (gnosis-update-thema id "Question" (list reference "left")
                              (list answer) "Explanation" nil nil "image-occlusion")
         (unwind-protect
             (with-current-buffer buffer
               (cl-letf (((symbol-function 'gnosis-image--decode) (lambda (_) '(image :type png)))
                         ((symbol-function 'svg-image) (lambda (&rest _) '(image :type svg)))
                         ((symbol-function 'image-type-available-p) (lambda (_) t))
                         ((symbol-function 'gnosis-image-input) (lambda (&rest _) (ert-fail "Separate viewer")))
                         ((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "Self-report")))
                         ((symbol-function 'gnosis--read-string-with-input-method)
                          (lambda (_ expected)
                            (should (equal expected answer))
                            (should (eq (current-buffer) buffer))
                            (let ((pos (text-property-not-all (point-min) (point-max) 'gnosis-image-mask nil)))
                              (should pos)
                              (should-not (nth 2 (get-text-property pos 'gnosis-image-mask))))
                            text)))
                 (let ((pending (gnosis-review-image-occlusion id)))
                   (should (eq (car pending) correct))
                   (should (plist-get (cdr pending) :image))
                   (let ((pos (text-property-not-all (point-min) (point-max) 'gnosis-image-mask nil)))
                     (should (nth 2 (get-text-property pos 'gnosis-image-mask))))
                   (should-not (gnosis-select '* 'review-events)))))
           (kill-buffer buffer))))))

(ert-deftest gnosis-image-occlusion-typed-cancel-and-owner-guards ()
  (dolist (fault '(quit state mode thema resource database))
    (gnosis-test-with-db
     (let* ((id (gnosis-test-image--add "image-occlusion"))
            (buffer (gnosis-review--setup-buffer (list id)))
            (database gnosis-db))
       (unwind-protect
           (with-current-buffer buffer
             (cl-letf (((symbol-function 'gnosis-image--decode) (lambda (_) '(image :type png)))
                       ((symbol-function 'svg-image) (lambda (&rest _) '(image :type svg)))
                       ((symbol-function 'image-type-available-p) (lambda (_) t))
                       ((symbol-function 'gnosis--read-string-with-input-method)
                        (lambda (&rest _)
                          (pcase fault
                            ('quit (signal 'quit nil))
                            ('state (setf (gnosis-review-state-event-id gnosis-review--state) "changed"))
                            ('mode (fundamental-mode))
                            ('thema (gnosis-update 'extras '(= parathema "changed") `(= id ,id)))
                            ('resource
                             (with-temp-file (alist-get 'path (gnosis-image-resolve
                                                              (car (gnosis-get 'hypothesis 'themata `(= id ,id)))))
                               (insert "corrupt")))
                            ('database (setq gnosis-db (gnosis-db--open gnosis-dir))))
                          "Left region")))
               (should (condition-case nil (progn (gnosis-review-image-occlusion id) nil)
                         ((error quit) t))))
             (should-not (gnosis-select '* 'review-events)))
         (unless (eq database gnosis-db) (gnosis-sqlite-close database))
         (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest gnosis-image-occlusion-feedback-restores-source-through-resize ()
  ;; One legacy single-rectangle row, then grouped rectangles under hide-all.
  (gnosis-test-image--feedback-resize gnosis-test-image--regions nil '(3.2))
  (gnosis-test-image--feedback-resize gnosis-test-image-targets--regions "hide-all" '(1.6 1.6 1.6)))

(ert-deftest gnosis-image-scheduled-pending-override-atomic-retry ()
  (gnosis-test-with-db
   (let* ((id (gnosis-test-image--add)) (buffer (gnosis-review--setup-buffer (list id))))
     (unwind-protect
         (with-current-buffer buffer
           (let* ((owner (gnosis-review--image-owner id))
                  (result (plist-put (gnosis-review-algorithm id nil) :image owner))
                  (override (gnosis-review--override-result result t))
                  (before (gnosis-select '* 'scheduler-state)))
             (should (equal (plist-get result :event-id) (plist-get override :event-id)))
             (should (eq owner (plist-get override :image)))
             (let ((execute (symbol-function 'gnosis-sqlite-execute)))
               (cl-letf (((symbol-function 'gnosis-sqlite-execute)
                          (lambda (db sql &optional values)
                            (when (string-match-p "INSERT INTO review_events" sql)
                              (signal 'quit nil))
                            (funcall execute db sql values))))
                 (should (eq 'quit (condition-case err (gnosis-review--write-result id t override)
                                     (quit (car err)))))))
             (should (equal before (gnosis-select '* 'scheduler-state)))
             (should-not (gnosis-select '* 'review-events))
             (gnosis-review--write-result id t override)
             (gnosis-review--write-result id t override)
             (should (= 1 (length (gnosis-select '* 'review-events))))))
       (kill-buffer buffer)))))

(ert-deftest gnosis-image-pending-drift-before-and-after-override ()
  (dolist (override-p '(nil t))
    (dolist (mutation '(state thema extras resource connection))
      (gnosis-test-with-db
       (let* ((id (gnosis-test-image--add)) (buffer (gnosis-review--setup-buffer (list id)))
              (database gnosis-db))
         (unwind-protect
             (with-current-buffer buffer
               (let* ((owner (gnosis-review--image-owner id))
                      (result (plist-put (gnosis-review-algorithm id nil) :image owner))
                      (result (if override-p (gnosis-review--override-result result t) result)))
                 (pcase mutation
                   ('state (setf (gnosis-review-state-event-id gnosis-review--state) "different"))
                   ('thema (gnosis-update 'themata '(= keimenon "Changed") `(= id ,id)))
                   ('extras (gnosis-update 'extras '(= parathema "Changed") `(= id ,id)))
                   ('resource (let ((scene (gnosis-image-resolve (car (gnosis-get 'hypothesis 'themata `(= id ,id))))))
                                (with-temp-file (alist-get 'path scene) (insert "corrupt"))))
                   ('connection (setq gnosis-db (gnosis-db--open gnosis-dir))))
                 (should-error (gnosis-review--image-check id owner))
                 (should-error (gnosis-review--write-result id override-p result))
                 (should-not (gnosis-select '* 'review-events))))
           (unless (eq gnosis-db database) (gnosis-sqlite-close database))
           (kill-buffer buffer)))))))

(ert-deftest gnosis-image-and-model-guards-coexist-through-overrides ()
  (dolist (corrupt '(image model))
    (gnosis-test-with-db
     (let ((scene-file (expand-file-name "scene.json" gnosis-dir))
           (obj-file (expand-file-name "shape.obj" gnosis-dir)))
       (with-temp-file obj-file (insert "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n"))
       (with-temp-file scene-file
         (insert "{\"objects\":[{\"id\":\"shape\",\"label\":\"Shape\",\"path\":\"shape.obj\"}],\"initial_view\":[0,-90,1],\"license\":\"Original\",\"source\":\"ERT\"}"))
       (let* ((reference (gnosis-model-import scene-file))
              (image (gnosis-image-import (gnosis-test-image--file)))
              (id (gnosis-generate-id)))
         (gnosis-add-thema-fields "model" "Select shape" (list reference "0" "-90" "1")
                                  '("shape") (format "[[gnosis-image:%s]]" image) nil 0 nil nil id)
         (let ((buffer (gnosis-review--setup-buffer (list id))))
           (unwind-protect
               (with-current-buffer buffer
                 (let* ((model (list gnosis-db
                                     (gnosis-select '[type keimenon hypothesis answer] 'themata `(= id ,id))
                                     buffer gnosis-review--state
                                     (copy-tree (gnosis-review--state-data gnosis-review--state))))
                        (owner (cl-letf (((symbol-function 'gnosis-image--decode) #'ignore))
                                 (gnosis-review--image-owner id)))
                        (result (append (gnosis-review-algorithm id nil) (list :model model :image owner)))
                        (override (gnosis-review--override-result result t)))
                   (should (eq model (plist-get override :model)))
                   (should (eq owner (plist-get override :image)))
                   (let ((file (if (eq corrupt 'image)
                                   (alist-get 'path (gnosis-image-resolve image))
                                 (expand-file-name "shape.obj"
                                                   (expand-file-name (car (split-string reference "/"))
                                                                     (gnosis-assets-root))))))
                     (with-temp-file file (insert "corrupt")))
                   (should-error (gnosis-review--write-result id t override))
                   (should-not (gnosis-select '* 'review-events))))
             (kill-buffer buffer))))))))

(provide 'gnosis-test-image)
;;; gnosis-test-image.el ends here
