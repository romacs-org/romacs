;;; romacs-package-tests.el --- GNU's installer, off the main VM  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Against GNU's own package-resources archive, so no network.

;;; Code:

(require 'ert)
(require 'romacs-package)

(defconst romacs-package-tests--archive
  (expand-file-name "package-resources/"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defmacro romacs-package-tests--with-archive (&rest body)
  "Run BODY with a private package directory and GNU's test archive."
  (declare (indent 0))
  `(let* ((package-user-dir (make-temp-file "romacs-package-" t))
          (package-gnupghome-dir (expand-file-name "gnupg" package-user-dir))
          (package-archives `(("test" . ,romacs-package-tests--archive)))
          (package-check-signature nil)
          (package-selected-packages nil)
          (package-alist nil)
          (package-activated-list nil)
          (package-archive-contents nil)
          (load-path load-path))
     (unwind-protect
         (progn (package-refresh-contents) (package-read-all-archive-contents) ,@body)
       (delete-directory package-user-dir t))))

(defun romacs-package-tests--elc-files ()
  (directory-files-recursively package-user-dir "\\.elc\\'"))

(ert-deftest romacs-package-installs-with-gnus-code-and-compiles-nothing ()
  (romacs-package-tests--with-archive
    (package-install 'simple-single)
    (should (package-installed-p 'simple-single))
    (should (require 'simple-single nil t))
    (should-not (romacs-package-tests--elc-files))))

(ert-deftest romacs-package-saves-selected-beside-the-packages ()
  (romacs-package-tests--with-archive
    (package-install 'simple-single)
    (should (memq 'simple-single package-selected-packages))
    (should (equal (with-temp-buffer
                     (insert-file-contents (romacs-package--selected-file))
                     (read (current-buffer)))
                   package-selected-packages))))

(ert-deftest romacs-package-an-interrupted-save-keeps-the-selection ()
  "A write cut short leaves the list saved before, whole."
  (let* ((package-user-dir (make-temp-file "romacs-package-save-" t)) (after-init-time t)
         (package-selected-packages nil) (write (symbol-function 'write-region)))
    (unwind-protect
        (progn
          (romacs-package--save-selected '(one two))
          (cl-letf (((symbol-function 'write-region)
                     (lambda (start end file &rest rest)
                       (when (and (null end) (null start)) (setq start (point-min) end (min 3 (point-max))))
                       (apply write start end file rest)
                       (unless (equal start "") (error "Cut short")))))
            (should-error (romacs-package--save-selected '(one two three))))
          (setq package-selected-packages nil)
          (romacs-package--read-selected)
          (should (equal package-selected-packages '(one two)))
          (should (equal (directory-files package-user-dir nil "selected") '("selected-packages.eld"))))
      (delete-directory package-user-dir t))))

(ert-deftest romacs-package-installs-in-a-worker ()
  "A worker installs; the session takes the result in when it ends.
A worker needs a world to adopt: harness/packages_live.py runs the session."
  (skip-unless (eq isolate-boot 'world))
  (romacs-package-tests--with-archive
    (should-not (package-installed-p 'simple-single))
    (let ((future (romacs-package--spawn 'package-install '(simple-single))))
      (should (isolate-await future 120))
      (should-not (assq 'simple-single package-alist))
      (should-not (memq 'simple-single package-activated-list))
      (romacs-package--settled (isolate-await future 120))
      (should (package-installed-p 'simple-single))
      (should (memq 'simple-single package-activated-list))
      (should (memq 'simple-single package-selected-packages))
      (should (require 'simple-single nil t))
      (should-not (romacs-package-tests--elc-files)))))

(ert-deftest romacs-package-worker-failure-reaches-the-session ()
  (skip-unless (eq isolate-boot 'world))
  (romacs-package-tests--with-archive
    (let ((future (romacs-package--spawn 'package-install '(no-such-package))))
      (should-error (isolate-await future 120))
      (should-not (package-installed-p 'no-such-package)))))

(ert-deftest romacs-package-cold-callers-share-a-worker ()
  "Two requests made before delivery get the same fetch of the local archive."
  (let ((isolate-boot 'source)
        (isolate-zygotes nil))
    (romacs-package-tests--with-archive
      (let* ((package-archive-contents nil)
             (future (romacs-package--refresh)))
        (should (eq future (romacs-package--refresh)))
        (romacs-package--settled (isolate-await future 30))
        (should (assq 'simple-single package-archive-contents))
        (should-not romacs-package--refreshes)))))

(ert-deftest romacs-package-refresh-preserves-unrecorded-selections ()
  "A migrated package and its dependency survive a refresh before the first menu visit."
  (romacs-package-tests--with-archive
    (package-install 'simple-depend)
    (delete-file (romacs-package--selected-file))
    (setq package-selected-packages nil)
    (let ((isolate-boot 'source)
          (isolate-zygotes nil)
          (after-init-time t))
      (romacs-package--settled (isolate-await (romacs-package--refresh) 30)))
    (should-not (file-exists-p (romacs-package--selected-file)))
    (should (package-installed-p 'simple-depend))
    (should-not (package--removable-packages))
    (should (package--user-selected-p 'simple-depend))
    (should-not (package--user-selected-p 'simple-single))))

(ert-deftest romacs-package-cold-refresh-outlives-a-waiter ()
  "Two callers share a refresh.  A failed refresh allows a new attempt."
  (romacs-package-tests--with-archive
    (let ((package-archive-contents nil)
          (package--initialized t)
          (await (symbol-function 'isolate-await))
          jobs)
      (cl-letf (((symbol-function 'romacs-package--session-p) (lambda () t))
                ((symbol-function 'romacs-package--spawn)
                 (lambda (command args)
                   (should (eq command 'package-refresh-contents))
                   (should-not args)
                   (car (push (romacs--isolate-future nil 0 nil) jobs)))))
        ;; The first caller quits while the worker is still fetching.
        (cl-letf (((symbol-function 'isolate-await)
                   (lambda (_) (signal 'quit nil))))
          (should (eq (condition-case nil (package--archives-initialize)
                        (quit 'interrupted))
                      'interrupted)))
        (cl-letf (((symbol-function 'isolate-await)
                   (lambda (future)
                     (romacs--isolate-resolve future 'error '(file-error ("offline")))
                     (funcall await future))))
          (should-error (package--archives-initialize) :type 'file-error))
        (should (= (length jobs) 1))
        ;; A list that cannot be read is the caller's error too, and an open
        ;; menu fetches no other.  The next
        ;; attempt succeeds, reading the fixture's local archive.
        (cl-letf (((symbol-function 'isolate-await)
                   (lambda (future)
                     (romacs--isolate-resolve future 'done nil)
                     (funcall await future))))
          (with-temp-buffer
            (rename-buffer "*Packages*")
            (package-menu-mode)
            (let ((package-read-archive-hook (list (lambda (_) (error "Cut short")))))
              (should-error (package--archives-initialize))))
          (should (= (length jobs) 2))
          (package--archives-initialize))
        (should (= (length jobs) 3))
        (should (assq 'simple-single package-archive-contents))))))

(ert-deftest romacs-package-settling-twice-leaves-one-descriptor ()
  (romacs-package-tests--with-archive
    (package-install 'simple-single)
    (romacs-package--settled)
    (romacs-package--settled)
    (should (= 1 (length (cdr (assq 'simple-single package-alist)))))))

(ert-deftest romacs-package-deleting-the-last-empties-the-selection ()
  (romacs-package-tests--with-archive
    (let ((after-init-time (current-time)))
      (package-install 'simple-single)
      (package-delete (cadr (assq 'simple-single package-alist)))
      (should-not package-selected-packages)
      (should-not (with-temp-buffer
                    (insert-file-contents (romacs-package--selected-file))
                    (read (current-buffer)))))))

(defun romacs-package-tests--menu-action (name mark)
  "Mark NAME with MARK and let its worker finish from another buffer."
  (goto-char (point-min))
  (search-forward name)
  (funcall mark)
  (let ((after-init-time t)
        (isolate-boot 'source)
        (isolate-zygotes nil)
        (romacs-package--queue nil)
        (romacs-package--running nil))
    (cl-letf (((symbol-function 'romacs-package--session-p) #'always))
      (package-menu-execute t))
    (with-temp-buffer (isolate-await romacs-package--running 30))
    (should-not romacs-package--running)))

(ert-deftest romacs-package-menu-deleting-last-selection-leaves-removable-dependencies ()
  (romacs-package-tests--with-archive
    (package-install 'simple-depend)
    (with-temp-buffer
      (rename-buffer "*Packages*")
      (package-menu-mode)
      (package-menu--generate nil '(simple-depend simple-single))
      (romacs-package-tests--menu-action "simple-depend" #'package-menu-mark-delete)
      (should-not (package-installed-p 'simple-depend))
      (should-not package-selected-packages)
      (should-not (with-temp-buffer
                    (insert-file-contents (romacs-package--selected-file))
                    (read (current-buffer))))
      (should (package-installed-p 'simple-single))
      (package-autoremove t)
      (should-not (package-installed-p 'simple-single)))))

;; A second mark once lay its band on the first one's, and the filter of
;; marked packages kept the letters without a band.
(ert-deftest romacs-package-menu-shows-one-band-for-each-mark ()
  (romacs-package-tests--with-archive
    (package-install 'simple-depend)
    (with-temp-buffer
      (package-menu-mode)
      (package-menu--generate nil '(simple-depend simple-single))
      (goto-char (point-min))
      (search-forward "simple-single")
      (beginning-of-line)
      (save-excursion (package-menu-mark-delete))
      (save-excursion (package-menu-mark-install))
      (let ((shown (lambda () (cons (char-after) (mapcar (lambda (overlay) (overlay-get overlay 'face)) (overlays-at (point)))))))
        (should (equal (funcall shown) '(?I package-mark-install-line)))
        (package-menu-filter-marked)
        (goto-char (point-min))
        (should (= (count-lines (point-min) (point-max)) 1))
        (should (equal (funcall shown) '(?I package-mark-install-line)))))))

(ert-deftest romacs-package-menu-short-names-leave-the-sort-mark ()
  (with-temp-buffer
    (package-menu-mode)
    (setq tabulated-list-sort-key '("Package")
          tabulated-list-entries
          (list (list (package-desc-create :name 'coastline) ["coastline" "2.1" "new" "test" "Maps"])))
    ;; A fallback font may draw the sort triangle two cells wide.
    (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 62))
              ((symbol-function 'string-pixel-width)
               (lambda (text &rest _) (if (equal text (string tabulated-list-gui-sort-indicator-asc)) 20 10))))
      (package-menu--display nil nil)
      (should (string-search (string tabulated-list-gui-sort-indicator-asc) (nth 2 header-line-format)))
      (should (string-search "Version" (nth 2 header-line-format))))))

(ert-deftest romacs-package-menu-colours-only-the-status ()
  (romacs-package-tests--with-archive
    (with-temp-buffer
      (package-menu-mode)
      (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 120)))
        (package-menu--generate nil '(simple-single)))
      (dolist (cell '(("available" . package-status-available) ("1.3" . romacs-ui-row-muted)
                      ("test" . romacs-ui-row-muted)))
        (goto-char (point-min))
        (search-forward (car cell))
        (should (eq (get-text-property (1- (point)) 'font-lock-face) (cdr cell)))))))

(ert-deftest romacs-package-menu-narrow-window-keeps-the-description ()
  (romacs-package-tests--with-archive
    (with-temp-buffer
      (package-menu-mode)
      (let (width)
        (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) width)))
          (cl-flet ((shown (columns)
                      (setq width columns)
                      (package-menu--generate nil '(simple-single))
                      (let ((text (concat (nth 2 header-line-format) (buffer-string))))
                        (mapcar (lambda (said) (and (string-search said text) t))
                                '("Archive" "test" "Version" "1.3" "Status" "available" "A single-file package")))))
            (should (equal (shown 120) '(t t t t t t t)))
            (should (equal (shown 70) '(nil nil t t t t t)))
            (should (equal (shown 60) '(nil nil nil nil t t t)))
            ;; What is not shown still sorts, and is back with the room.
            (tabulated-list--sort-by-column-name "Version")
            (should (equal (shown 120) '(t t t t t t t)))))))))

(defvar hl-line-overlay)

(ert-deftest romacs-package-menu-chooses-its-columns-again-with-its-width ()
  "An open menu that is split and joined leaves columns out and has them back;
its marks, its point and the row it shows as selected stay."
  (romacs-package-tests--with-archive
    (save-window-excursion
      (switch-to-buffer (generate-new-buffer "*menu*"))
      (unwind-protect
          (let ((width 120))
            (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) width)))
              (package-menu-mode)
              (package-menu--generate nil '(simple-single simple-depend multi-file))
              (package-menu-mark-install)
              (romacs-list-highlight)
              (let ((id (tabulated-list-get-id)))
                (cl-flet ((resized (columns archive)
                            (setq width columns)
                            (romacs-list--resized (selected-window))
                            (should (eq archive (and (string-search "Archive" (nth 2 header-line-format)) t)))
                            (should (eq (tabulated-list-get-id) id))
                            (should (= (overlay-start hl-line-overlay) (pos-bol)))
                            (should (> (overlay-end hl-line-overlay) (pos-eol)))
                            (should (= (char-after (point-min)) ?I))
                            (should (seq-some (lambda (overlay) (overlay-get overlay 'romacs-list-marked))
                                              (overlays-at (point-min))))))
                  (resized 70 nil)
                  (should (string-match-p "simple-depend  +[0-9]" (buffer-string)))
                  (should (string-search "Version" (nth 2 header-line-format)))
                  (resized 54 nil)
                  (resized 120 t)))))
        (kill-buffer)))))

(ert-deftest romacs-package-menu-icons-are-drawn-beside-the-names ()
  "They follow the options with marks and point kept, and are no part of a
row's text, of its button or of the room a name has."
  (require 'romacs-icons-roles)
  (romacs-package-tests--with-archive
    (with-temp-buffer
      (let ((romacs-icons--font t) (mode romacs-icons-mode) (wide (make-symbol (make-string package-name-column-width ?w)))
            (icon (lambda () (jit-lock-fontify-now) (get-text-property (+ (pos-bol) 2) 'display))))
        (unwind-protect
            (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 120)))
              (romacs-icons-mode 1)
              (package-menu-mode)
              (push (list wide (package-desc-create :name wide :version '(1) :summary "s" :archive "test")) package-archive-contents)
              (package-menu--generate nil (list 'simple-single 'simple-depend wide))
              (goto-char (point-min))
              (search-forward (symbol-name wide))
              (should (looking-at-p " +1 "))
              (goto-char (point-min))
              (search-forward "simple-single")
              (let ((id (tabulated-list-get-id)))
                (save-excursion (package-menu-mark-install))
                (dolist (shown '(t nil t))
                  (romacs-icons-mode (if shown 1 -1))
                  (should (eq (tabulated-list-get-id) id))
                  (should (equal (and shown (substring-no-properties (romacs-icons-for-role 'package-available)))
                                 (when-let* ((drawn (funcall icon))) (substring-no-properties drawn))))
                  (should (string-match-p (if shown "\\`I   simple-single " "\\`I simple-single ")
                                          (buffer-substring-no-properties (pos-bol) (pos-eol))))
                  (should (equal (button-label (button-at (+ (pos-bol) (if shown 4 2)))) "simple-single")))
                ;; A row put elsewhere takes no icon along.
                (funcall icon)
                (let ((row (filter-buffer-substring (pos-bol) (pos-eol))))
                  (should-not (seq-some (lambda (at) (stringp (get-text-property at 'display row)))
                                        (number-sequence 0 (1- (length row))))))))
          (romacs-icons-mode (if mode 1 -1)))))))

(ert-deftest romacs-package-menu-narrowed-keeps-marks-and-rows ()
  "Icons turned off while a marked row is out of sight leave its mark and
the narrowing as they were."
  (romacs-package-tests--with-archive
    (with-temp-buffer
      (let ((romacs-icons--font t) (romacs-icons-mode t))
        (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 120)))
          (package-menu-mode)
          (package-menu--generate nil '(simple-single simple-depend))
          (goto-char (point-min))
          (search-forward "simple-depend")
          (save-excursion (package-menu-mark-install))
          (goto-char (point-min))
          (search-forward "simple-single")
          (narrow-to-region (pos-bol) (pos-bol 2))
          (romacs-icons-mode -1)
          (should (string-match-p "\\`  simple-single .*\n\\'" (buffer-substring-no-properties (point-min) (point-max))))
          (widen)
          (goto-char (point-min))
          (should (re-search-forward "^I simple-depend " nil t)))))))

(ert-deftest romacs-package-menu-keeps-manual-name-width ()
  (romacs-package-tests--with-archive
    (with-temp-buffer
      (package-menu-mode)
      (package-menu--generate nil '(simple-single simple-depend))
      (goto-char (point-min))
      (tabulated-list-widen-current-column 3)
      (let ((wide (cadr (aref tabulated-list-format 0))))
        (package-menu-filter-by-name "simple")
        (should (= wide (cadr (aref tabulated-list-format 0))))
        (package-menu-clear-filter)
        (should (= wide (cadr (aref tabulated-list-format 0))))))))

(ert-deftest romacs-package-menu-column-is-back-as-wide-as-it-was ()
  "A column the user widened, left out in a narrow window, keeps that width."
  (romacs-package-tests--with-archive
    (with-temp-buffer
      (let ((width 120))
        (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) width)))
          (package-menu-mode)
          (package-menu--generate nil '(simple-single))
          (search-forward "1.3")
          (backward-char)
          (tabulated-list-widen-current-column 3)
          (let ((wide (nth 1 (aref tabulated-list-format 1))))
            (should (= wide (+ package-version-column-width 3)))
            (setq width 54)
            (romacs-package--fit)
            (should (= (nth 1 (aref tabulated-list-format 1)) 0))
            (romacs-package--fit)
            (setq width 120)
            (romacs-package--fit)
            (should (= (nth 1 (aref tabulated-list-format 1)) wide))))))))

(ert-deftest romacs-package-menu-restores-many-marks-in-one-pass ()
  "A new width finds the rows of all the marks without a search for each."
  (with-temp-buffer
    (let ((width 120) (calls 0))
      (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) width)))
        (package-menu-mode)
        (setq tabulated-list-entries
              (cl-loop for i below 200 for name = (format "pack%03d" i)
                       collect (list (package-desc-create :name (intern name) :version '(1 2))
                                     (vector (list name) "1.2" "obsolete" "gnu" "A package"))))
        (package-menu--display nil nil)
        (goto-char (point-min))
        (while (not (eobp)) (package-menu--put-mark (if (= 0 (% (line-number-at-pos) 2)) "D" "I")))
        (setq width 54)
        (let ((search (symbol-function 'text-property-any)))
          (cl-letf (((symbol-function 'text-property-any) (lambda (&rest args) (cl-incf calls) (apply search args))))
            (romacs-package--fit)))
        (should (< calls 10))
        (goto-char (point-min))
        (dotimes (i 200)
          (should (= (char-after) (if (= 0 (% i 2)) ?I ?D)))
          (forward-line))))))

;; The commands that mark stay on the last row, and the loop that calls them
;; ends past it.
(ert-deftest romacs-package-menu-marks-an-upgrade-on-the-last-row ()
  (romacs-package-tests--with-archive
    (with-temp-buffer
      (package-menu-mode)
      (package-menu--generate nil '(simple-depend simple-single))
      (goto-char (point-max))
      (forward-line -1)
      (let ((last (tabulated-list-get-id)) (status (symbol-function 'package-menu-get-status)) (asked 0))
        (cl-letf (((symbol-function 'package-menu--find-upgrades) (lambda () `((,(package-desc-name last) . ,last))))
                  ((symbol-function 'package-menu-get-status)
                   (lambda ()
                     (when (> (cl-incf asked) 9) (error "The last row is marked for ever"))
                     (funcall status))))
          (package-menu-mark-upgrades)))
      (should (= (char-after) ?I)))))

(ert-deftest romacs-package-menu-updates-on-worker-completion ()
  (romacs-package-tests--with-archive
    (with-temp-buffer
      (rename-buffer "*Packages*")
      (package-menu-mode)
      (package-menu--generate nil '(simple-single))
      (package-menu--set-mode-line-format)
      (dolist (action '((package-menu-mark-install "installed" "Installed: 1")
                        (package-menu-mark-delete "available" "Installed: 0")))
        (romacs-package-tests--menu-action "simple-single" (car action))
        (goto-char (point-min))
        (search-forward "simple-single")
        (should (equal (package-menu-get-status) (cadr action)))
        (should-not (cl-some (lambda (ov) (overlay-get ov 'pkg-menu-ov))
                             (overlays-in (point-min) (point-max))))
        (should (string-match-p (nth 2 action) (apply #'concat package-menu-mode-line-info)))))))

(defun romacs-package-tests--other-archive ()
  "Return a second archive with a distinguishable copy of simple-single."
  (let ((dir (expand-file-name "other/" package-user-dir)))
    (make-directory dir)
    (copy-file (expand-file-name "archive-contents" romacs-package-tests--archive)
               (expand-file-name "archive-contents" dir))
    (with-temp-file (expand-file-name "simple-single-1.3.el" dir)
      (insert-file-contents
       (expand-file-name "simple-single-1.3.el" romacs-package-tests--archive))
      (goto-char (point-max))
      (insert "\n;; From the other archive\n"))
    (cons "other" dir)))

(ert-deftest romacs-package-menu-installs-from-the-selected-archive ()
  "Two archives offer the same version with different contents."
  (dolist (first '(nil t))
    (romacs-package-tests--with-archive
      (let* ((other (romacs-package-tests--other-archive))
             (package-archives (if first (cons other package-archives)
                                 (append package-archives (list other))))
             (package--initialized nil))
        (package-refresh-contents)
        (package-read-all-archive-contents)
        (with-temp-buffer
          (package-menu-mode)
          (let ((package-menu--hide-packages nil))
            (package-menu--refresh '(simple-single)))
          (should (= (length tabulated-list-entries) 2))
          (let ((chosen (cl-find "other" (mapcar #'car tabulated-list-entries)
                                 :key #'package-desc-archive :test #'equal)))
            (should chosen)
            (romacs-package--job 'package-menu--perform-transaction
                                 (romacs-package--crossing (list (list chosen) nil)))))
        (with-temp-buffer
          (insert-file-contents
           (expand-file-name "simple-single-1.3/simple-single.el" package-user-dir))
          (should (search-forward "From the other archive" nil t)))))))

(ert-deftest romacs-package-a-descriptor-crosses-by-name-and-version ()
  (romacs-package-tests--with-archive
    (let* ((desc (cadr (assq 'simple-single package-archive-contents)))
           (crossing (romacs-package--crossing (list desc 'other))))
      (should (eq (romacs-package--crossed (car crossing)) desc))
      (should (eq (cadr crossing) 'other))
      (setf (package-desc-version desc) '(2 0))
      (should-error (romacs-package--crossed crossing) :type 'user-error))))

(ert-deftest romacs-package-installed-selection-keeps-its-directory ()
  (romacs-package-tests--with-archive
    (let* ((archive (cadr (assq 'simple-single package-archive-contents)))
           (one (copy-package-desc archive))
           (two (copy-package-desc archive))
           (package-alist (list (list 'simple-single one two))))
      (setf (package-desc-dir one) "/one/simple-single-1.3"
            (package-desc-dir two) "/two/simple-single-1.3")
      (let ((installed (romacs-package--crossing two)))
        (should (eq (romacs-package--crossed (romacs-package--crossing archive)) archive))
        (should (eq (romacs-package--crossed installed) two))
        (let ((package-alist (list (list 'simple-single one))))
          (should-error (romacs-package--crossed installed) :type 'user-error))))))

(ert-deftest romacs-package-review-stays-with-the-user ()
  (romacs-package-tests--with-archive
    (let ((this-command 'package-install)
          (package-review-policy nil)
          (romacs-package--queue nil)
          (romacs-package--running 'earlier)
          asked)
      (cl-letf (((symbol-function 'romacs-package--session-p) #'always)
                ((symbol-function 'romacs-package--spawn) (lambda (&rest _) (ert-fail "Sent review to a worker")))
                ((symbol-function 'read-multiple-choice) (lambda (&rest _) (setq asked t) '(?n))))
        (let ((package-review-policy t)) (package-install 'simple-single))
        (should-not asked)
        (setq romacs-package--running nil)
        (should-error (romacs-package--next))
        (should asked)
        (should-not romacs-package--running)
        (should-not (package-installed-p 'simple-single))))))

(ert-deftest romacs-package-lisp-callers-get-gnus-call ()
  "A Lisp caller, and anything out of a session, expects the package afterwards."
  (romacs-package-tests--with-archive
    (let ((this-command 'other))
      (package-install 'simple-single)
      (should (package-installed-p 'simple-single)))))

(defvar romacs-package-tests--autoloads nil)

(defun romacs-package-tests--write (name version result &optional form requirements)
  "An installed package NAME at VERSION whose function NAME returns RESULT.
Its library evaluates FORM first.  The package needs REQUIREMENTS."
  (let ((dir (expand-file-name (format "%s-%s" name version) package-user-dir)))
    (make-directory dir t)
    (with-temp-file (expand-file-name (format "%s-pkg.el" name) dir)
      (prin1 `(define-package ,(symbol-name name) ,version "doc" ',requirements) (current-buffer)))
    (with-temp-file (expand-file-name (format "%s-autoloads.el" name) dir)
      (prin1 `(push ,version romacs-package-tests--autoloads) (current-buffer))
      (prin1 '(add-to-list 'load-path (directory-file-name (file-name-directory load-file-name)))
             (current-buffer)))
    (with-temp-file (expand-file-name (format "%s.el" name) dir)
      (prin1 `(progn ,form (defun ,name () ',result) (provide ',name)) (current-buffer)))
    dir))

(defun romacs-package-tests--loaded-pair ()
  "Two independent packages at 1.0, both loaded, in the order they activate."
  (let* ((base (format "rp-pair-%d" (random 1000000)))
         (names (list (intern (concat base "-a")) (intern (concat base "-b")))))
    (dolist (name names) (romacs-package-tests--write name "1.0" 'one))
    (romacs-package--settled)
    (mapc #'require names)
    (let ((ordered (mapcar #'car package-alist)))
      (should (equal (sort (copy-sequence ordered) #'string<) names))
      (dolist (name names)
        (push (file-name-as-directory (romacs-package-tests--dir name "1.0")) load-path))
      ordered)))

(defun romacs-package-tests--dir (name version)
  (expand-file-name (format "%s-%s" name version) package-user-dir))

(defun romacs-package-tests--upgrade (name &optional form requirements)
  "Replace NAME 1.0 on disk with 2.0, as a worker does.
FORM and REQUIREMENTS are as in `romacs-package-tests--write'."
  (romacs-package-tests--write name "2.0" 'two form requirements)
  (delete-directory (romacs-package-tests--dir name "1.0") t))

(defun romacs-package-tests--future (state value)
  (let ((future (romacs--isolate-future nil 0 nil)))
    (romacs--isolate-resolve future state value)
    future))

(defun romacs-package-tests--finish (state value)
  "End an upgrade of everything as STATE with VALUE; the (TEXT KIND) it reported."
  (let ((romacs-package--queue nil) (romacs-package--running nil) said)
    (cl-letf (((symbol-function 'romacs-layer-notify)
               (lambda (text &optional kind) (push (list text kind) said))))
      (romacs-package--finish (romacs-package-tests--future state value) 'package-upgrade-all nil))
    (should (= (length said) 1))
    (car said)))

(defun romacs-package-tests--should-retire (names)
  "Neither spelling of the directories NAMES had at 1.0 is searched."
  (dolist (name names)
    (let ((dir (romacs-package-tests--dir name "1.0")))
      (should-not (member dir load-path))
      (should-not (member (file-name-as-directory dir) load-path)))))

(ert-deftest romacs-package-autoremove-after-restart ()
  (romacs-package-tests--with-archive
    (package-install 'simple-depend)
    (setq package-alist nil package-selected-packages nil)
    (package-load-all-descriptors)
    (should (eq (package-desc-name (car (package--removable-packages))) 'simple-single))
    (package-autoremove t)
    (should-not (package-installed-p 'simple-single))
    (should-not (package-installed-p 'simple-depend))
    (should-not package-selected-packages)))

(ert-deftest romacs-package-delete-keeps-dependencies-and-only-surviving-versions ()
  (romacs-package-tests--with-archive
    (package-install 'simple-depend)
    (let ((required (package-get-descriptor 'simple-single 'installed)))
      (should-error (package-delete required))
      (should (package-installed-p required))
      (package-load-descriptor (romacs-package-tests--write 'simple-single "1.2" t))
      (cl-letf (((symbol-function 'yes-or-no-p) #'always))
        (should-error (package-delete required)))
      (package-load-descriptor (romacs-package-tests--write 'simple-single "1.4" t))
      (let ((newest (package-get-descriptor 'simple-single 'installed)))
        (should (package-installed-p 'simple-single '(1 4)))
        (cl-letf (((symbol-function 'yes-or-no-p) #'always))
          (package-delete newest))
        (should-not (package-installed-p 'simple-single '(1 4)))
        (should (package-installed-p 'simple-single '(1 3)))))))

(ert-deftest romacs-package-activation-transitions ()
  "Keep the leading descriptors in order and retire only superseded paths."
  (let* ((before '((same . "/same") (gone . "/gone") (upgrade . "/old")))
         (same (package-desc-create :name 'same :dir "/same"))
         (new (package-desc-create :name 'new :dir "/new"))
         (old (package-desc-create :name 'upgrade :dir "/old"))
         (upgrade (package-desc-create :name 'upgrade :dir "/upgrade"))
         (after `((new ,new) (same ,same) (upgrade ,upgrade ,old)))
         (actions (romacs-package--activations before after)))
    (should (equal actions (list (cons new nil) (cons upgrade "/old"))))
    (should (eq (caar actions) new))
    (should (eq (caadr actions) upgrade))
    (should (equal (romacs-package--obsolete-dirs before after)
                   '("/gone" "/old")))))

(ert-deftest romacs-package-removal-retires-both-directory-spellings ()
  (romacs-package-tests--with-archive
    (let* ((name (intern (format "rp-del-%d" (random 1000000))))
           (romacs-package-tests--autoloads nil)
           (dir (romacs-package-tests--write name "1.0" 'one)))
      (romacs-package--settled)
      (should (member dir load-path))
      (push (file-name-as-directory dir) load-path)
      (romacs-package--settled)
      (should (equal romacs-package-tests--autoloads '("1.0")))
      (delete-directory dir t)
      (romacs-package--settled)
      (should-not (member dir load-path))
      (should-not (member (file-name-as-directory dir) load-path)))))

(ert-deftest romacs-package-queued-upgrade-keeps-the-old-version-on-rejection ()
  (romacs-package-tests--with-archive
    (let ((old (package-load-descriptor (romacs-package-tests--write 'simple-single "1.2" t)))
          (package-review-policy t)
          (romacs-package--queue nil)
          (romacs-package--running 'earlier)
          asked)
      (cl-letf (((symbol-function 'romacs-package--session-p) #'always)
                ((symbol-function 'read-multiple-choice) (lambda (&rest _) (setq asked t) '(?n))))
        (let ((this-command 'package-upgrade)) (package-upgrade 'simple-single))
        (setq romacs-package--running nil)
        (let ((this-command 'package-install)) (should-error (romacs-package--next)))
        (should asked)
        (should (package-installed-p old))
        (should-not (package-installed-p 'simple-single '(1 3)))
        (should-not romacs-package--queue)))))

(ert-deftest romacs-package-an-upgrade-reloads-what-the-old-one-loaded ()
  "The session runs the new code, with the old directory off `load-path'."
  (romacs-package-tests--with-archive
    (let ((name (intern (format "rp-up-%d" (random 1000000))))
          (romacs-package-tests--autoloads nil))
      (let ((old (romacs-package-tests--write name "1.0" 'one)))
        (romacs-package--settled)
        (require name)
        (should (eq (funcall name) 'one))
        (romacs-package-tests--write name "2.0" 'two)
        (delete-directory old t)
        (romacs-package--settled)
        (should (eq (funcall name) 'two))
        (should (equal romacs-package-tests--autoloads '("2.0" "1.0")))
        (should-not (member old load-path))
        (should-not (member (directory-file-name old) load-path))))))

(defun romacs-package-tests--broken-upgrade (state value)
  "Settle two upgrades, the first broken, and return the one report's text.
Their worker ended as STATE with VALUE."
  (let* ((after-init-time (current-time)) (romacs-package-tests--autoloads nil)
         (names (romacs-package-tests--loaded-pair)))
    (romacs-package-tests--upgrade (car names) '(error "Broken library"))
    (romacs-package-tests--upgrade (cadr names))
    (pcase-let ((`(,text ,kind) (romacs-package-tests--finish state value)))
      (should (eq (funcall (cadr names)) 'two))
      (should (member (romacs-package-tests--dir (cadr names) "2.0") load-path))
      (romacs-package-tests--should-retire names)
      (should (eq kind 'error))
      (should (string-search (format "%s: Broken library" (car names)) text))
      (should-not (string-search (symbol-name (cadr names)) text))
      text)))

(ert-deftest romacs-package-a-broken-upgrade-leaves-the-next-one-whole ()
  (romacs-package-tests--with-archive
    (let ((replace (symbol-function 'romacs-replace-file)) (saves 0))
      (cl-letf (((symbol-function 'romacs-replace-file)
                 (lambda (&rest args) (cl-incf saves) (apply replace args))))
        (romacs-package-tests--broken-upgrade 'done '((chosen) . nil)))
      (should (= saves 1))
      (should (memq 'chosen package-selected-packages)))))

(ert-deftest romacs-package-a-failed-worker-still-hands-over-its-upgrades ()
  (romacs-package-tests--with-archive
    (should (string-search "Archive offline"
                           (romacs-package-tests--broken-upgrade 'error '(error ("Archive offline")))))))

(ert-deftest romacs-package-an-upgrade-that-cannot-activate-is-not-reloaded ()
  "A missing requirement leaves the loaded code alone, and is reported."
  (romacs-package-tests--with-archive
    (let* ((romacs-package-tests--autoloads nil) (names (romacs-package-tests--loaded-pair)))
      (romacs-package-tests--upgrade (car names) nil '((rp-no-such-package "1")))
      (romacs-package-tests--upgrade (cadr names))
      (let ((said (romacs-package-tests--finish 'done nil)))
        (should (eq (funcall (car names)) 'one))
        (should (eq (funcall (cadr names)) 'two))
        (romacs-package-tests--should-retire names)
        (should (eq (cadr said) 'error))
        (should (string-search (symbol-name (car names)) (car said)))))))

(ert-deftest romacs-package-an-unreadable-descriptor-retires-nothing ()
  "Installed packages stay as they were until the whole list can be read."
  (romacs-package-tests--with-archive
    (let* ((romacs-package-tests--autoloads nil) (names (romacs-package-tests--loaded-pair))
           (path load-path) (installed package-alist)
           (broken (expand-file-name "aa-broken-1.0" package-user-dir)))
      (make-directory broken)
      (write-region "(define-package" nil (expand-file-name "aa-broken-pkg.el" broken) nil 'silent)
      (mapc #'romacs-package-tests--upgrade names)
      (should (eq (cadr (romacs-package-tests--finish 'done nil)) 'error))
      (should (equal load-path path))
      (should (eq package-alist installed))
      (delete-directory broken t)
      (should-not (cadr (romacs-package-tests--finish 'done nil)))
      (should (equal (mapcar #'funcall names) '(two two)))
      (romacs-package-tests--should-retire names))))

(ert-deftest romacs-package-an-open-menu-reads-no-half-of-the-descriptors ()
  "The package listed before the unreadable one is still new the next time."
  (romacs-package-tests--with-archive
    (let* ((romacs-package-tests--autoloads nil) (name (intern (format "aa-rp-%d" (random 1000000))))
           (broken (expand-file-name "zz-broken-1.0" package-user-dir)))
      (romacs-package-tests--write name "1.0" 'one)
      (make-directory broken)
      (write-region "(define-package" nil (expand-file-name "zz-broken-pkg.el" broken) nil 'silent)
      (with-temp-buffer
        (rename-buffer "*Packages*")
        (package-menu-mode)
        (should (eq (cadr (romacs-package-tests--finish 'done nil)) 'error))
        (should-not package-alist)
        (delete-directory broken t)
        (should-not (cadr (romacs-package-tests--finish 'done nil)))
        (should (memq name package-activated-list))))))

(defvar romacs-package-tests--on-load nil "What a reloaded library calls.")

(defun romacs-package-tests--jobs (function &optional refused)
  "Call FUNCTION in a session whose workers are futures it resolves.
Its arguments return the futures of the jobs started so far, oldest first,
and what was reported.  No worker takes the command REFUSED."
  (let ((after-init-time t) (noninteractive nil) (package-review-policy nil)
        (romacs-package--queue nil) (romacs-package--running nil) started said)
    (cl-letf (((symbol-function 'romacs-layer-notify) (lambda (text &optional _) (push text said)))
              ((symbol-function 'isolate-spawn)
               (lambda (_ command &rest _)
                 (when (eq command refused) (error "No room for a worker"))
                 (car (push (romacs--isolate-future nil 0 nil) started)))))
      (with-temp-buffer (funcall function (lambda () (reverse started)) (lambda () said))))))

(defun romacs-package-tests--resolve (future state)
  "Resolve FUTURE as STATE: how its callbacks ended, `quit', `error' or nil."
  (condition-case nil (ignore (romacs--isolate-resolve future state nil))
    (quit 'quit)
    (error 'error)))

(ert-deftest romacs-package-an-open-menu-without-archives-fetches-none ()
  (romacs-package-tests--with-archive
    (romacs-package-tests--jobs
     (lambda (jobs said)
       (let ((package-archives nil))
         (rename-buffer "*Packages*")
         (package-menu-mode)
         (package-menu--perform-transaction nil nil)
         (romacs-package-tests--resolve (car (funcall jobs)) 'done)
         (should (equal (funcall said) '("Packages updated ✅")))))
     'package-refresh-contents)))

(defun romacs-package-tests--failed-start (policy refused)
  "Cancel a job before one that cannot start, asked for under POLICY, and a third.
REFUSED is as in `romacs-package-tests--jobs'."
  (romacs-package-tests--with-archive
    (package-install 'simple-single)
    (romacs-package-tests--jobs
     (lambda (jobs said)
       (package-menu--perform-transaction '(first) nil)
       (let ((this-command 'package-install) (package-review-policy policy))
         (package-install 'simple-single nil 'interactive))
       (package-menu--perform-transaction '(third) nil)
       (should (eq (romacs-package-tests--resolve (car (funcall jobs)) 'cancelled) 'quit))
       (should (= (length (funcall jobs)) 2))
       (should (eq romacs-package--running (cadr (funcall jobs))))
       (should-not romacs-package--queue)
       (should (= (length (funcall said)) 1))
       (should (string-prefix-p "Simple-Single failed: " (car (funcall said)))))
     refused)))

(ert-deftest romacs-package-a-quit-outlives-a-review-that-cannot-start ()
  (romacs-package-tests--failed-start t nil))

(ert-deftest romacs-package-a-quit-outlives-a-refused-worker ()
  (romacs-package-tests--failed-start nil 'package-install))

(ert-deftest romacs-package-a-quit-review-starts-the-job-asked-for-meanwhile ()
  "So it does when the review was asked for now, and when it waited its turn.
Under a policy that still holds, that job runs here and reports its error."
  (dolist (waits '(nil t))
    (romacs-package-tests--with-archive
      (romacs-package-tests--jobs
       (lambda (jobs said)
         (when waits (package-menu--perform-transaction '(first) nil))
         (cl-letf (((symbol-function 'read-multiple-choice)
                    (lambda (&rest _)
                      (let ((package-review-policy nil)) (package-menu--perform-transaction '(last) nil))
                      (signal 'quit nil))))
           (let ((this-command 'package-install) (package-review-policy t))
             (should (eq (condition-case nil (ignore (package-install 'simple-single)) (quit 'quit))
                         (if waits nil 'quit))))
           (when waits
             (should (eq (romacs-package-tests--resolve (car (funcall jobs)) 'done) 'quit))))
         (should (equal (list (length (funcall jobs)) (length (funcall said))) (if waits '(2 1) '(0 1))))
         (should (eq romacs-package--running (cadr (funcall jobs))))
         (should-not romacs-package--queue))))))

(ert-deftest romacs-package-an-open-menu-keeps-its-rows-without-the-lists ()
  (romacs-package-tests--with-archive
    (with-temp-buffer
      (rename-buffer "*Packages*")
      (package-menu-mode)
      (package-menu--generate nil t)
      (let ((rows (buffer-string))
            (package-read-archive-hook (list (lambda (_) (error "Cut short")))))
        (should (string-search "simple-single" rows))
        (should (eq (cadr (romacs-package-tests--finish 'done nil)) 'error))
        (should (equal (buffer-string) rows))))))

(ert-deftest romacs-package-the-user-hears-the-error-of-a-job-asked-for-now ()
  "It ends the command; no toast says it again."
  (romacs-package-tests--with-archive
    (romacs-package-tests--jobs
     (lambda (_ said)
       (should-error (package-menu--perform-transaction nil nil))
       (should-not (funcall said))
       (should-not romacs-package--running))
     'package-menu--perform-transaction)))

(ert-deftest romacs-package-a-job-asked-for-while-settling-waits-its-turn ()
  "The menu dispatches from a reloading library: pending, behind the job before it."
  (romacs-package-tests--with-archive
    (let ((romacs-package-tests--autoloads nil) (name (car (romacs-package-tests--loaded-pair))) during)
      (romacs-package-tests--upgrade name '(funcall romacs-package-tests--on-load))
      (romacs-package-tests--jobs
       (lambda (jobs _)
         (package-menu--perform-transaction '(first) nil)
         (package-menu--perform-transaction '(second) nil)
         (let ((romacs-package-tests--on-load
                (lambda ()
                  (setq during (list (package-menu--perform-transaction '(third) nil)
                                     (length (funcall jobs))
                                     (eq romacs-package--running (car (funcall jobs))))))))
           (romacs--isolate-resolve (car (funcall jobs)) 'done nil))
         (should (equal during '(pending 1 t)))
         (should (= (length (funcall jobs)) 2))
         (should (eq romacs-package--running (cadr (funcall jobs))))
         (should (equal (mapcar (lambda (job) (nth 4 job)) romacs-package--queue) '((third))))
         (romacs--isolate-resolve (cadr (funcall jobs)) 'done nil)
         (romacs--isolate-resolve (nth 2 (funcall jobs)) 'done nil)
         (should-not romacs-package--running)
         (should (= (length (funcall jobs)) 3)))))))

(ert-deftest romacs-package-a-quit-starts-one-waiting-job ()
  "The quit of a cancelled worker, or of a library as it reloads, goes on."
  (dolist (state '(cancelled done))
    (romacs-package-tests--with-archive
      (let ((romacs-package-tests--autoloads nil))
        (romacs-package-tests--upgrade (car (romacs-package-tests--loaded-pair)) '(signal 'quit nil))
        (romacs-package-tests--jobs
         (lambda (jobs _)
           (dolist (name '(first second third)) (package-menu--perform-transaction (list name) nil))
           (should (eq (romacs-package-tests--resolve (car (funcall jobs)) state) 'quit))
           (should (= (length (funcall jobs)) 2))
           (should (eq romacs-package--running (cadr (funcall jobs))))
           (should (equal (mapcar (lambda (job) (nth 4 job)) romacs-package--queue) '((third))))))))))

(ert-deftest romacs-package-merging-a-worker-selection-is-idempotent ()
  (let* ((selected (list 'kept 'dropped))
         (changes '((installed) . (dropped)))
         (merged (romacs-package--merge-selection selected changes)))
    (should (equal selected '(kept dropped)))
    (should (memq 'installed merged))
    (should (memq 'kept merged))
    (should-not (memq 'dropped merged))
    (should (eq (romacs-package--merge-selection selected '(nil . nil)) selected))
    (should (equal (romacs-package--merge-selection merged changes) merged))
    (should-not (romacs-package--merge-selection '(dropped) '(nil dropped)))))

(ert-deftest romacs-package-a-job-changes-the-selection-it-changed ()
  "A selection made while a job ran survives its result."
  (romacs-package-tests--with-archive
    (let ((after-init-time (current-time)))
      (setq package-selected-packages '(made-meanwhile dropped))
      (romacs-package--settled '((installed) . (dropped)))
      (should (memq 'installed package-selected-packages))
      (should (memq 'made-meanwhile package-selected-packages))
      (should-not (memq 'dropped package-selected-packages)))))

(provide 'romacs-package-tests)
;;; romacs-package-tests.el ends here
