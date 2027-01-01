;;; romacs-landing-tests.el --- Landing launcher  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-landing)
(require 'romacs-mode-menu)

(defun romacs-landing-tests--visit (check &optional close)
  (let ((romacs-landing-hook (list (lambda () (insert "Extra content")))))
    (save-window-excursion
      (let ((buffer (generate-new-buffer "*Romacs*")))
        (unwind-protect
            (with-current-buffer buffer
              (switch-to-buffer (current-buffer))
              (use-local-map (let ((map (make-sparse-keymap)))
                               (keymap-set map "SPC" #'scroll-up-command)
                               (keymap-set map "q" (or close #'quit-window))
                               map))
              (romacs-landing)
              (setq buffer-read-only t)
              (funcall check)
              (should (string-suffix-p "Extra content" (buffer-string)))
              (should (= (how-many "Extra content" (point-min) (point-max)) 1))
              (should-not (buffer-modified-p))
              (should (eq (key-binding "q") (or close #'quit-window))))
          (kill-buffer buffer))))))

(defun romacs-landing-tests--at (command)
  (goto-char (or (text-property-any (point-min) (point-max) 'romacs-page-action command)
                 (ert-fail (list "Missing command" command)))))

(ert-deftest romacs-landing-release-keeps-the-focused-action ()
  (romacs-landing-tests--visit
   (lambda ()
     (romacs-landing-tests--at 'romacs-landing-chat)
     (romacs-landing--show-release romacs-landing--end "1.10.0")
     (should (eq (get-text-property (point) 'romacs-page-action) 'romacs-landing-chat))
     (goto-char (point-min))
     (should (search-forward "Romacs 1.10.0 is available." nil t))
     (should-not (get-text-property (1- (point)) 'romacs-page-action)))))

(ert-deftest romacs-landing-only-newer-stable-releases ()
  (let ((tag "https://github.com/romacs-org/romacs/releases/tag/v"))
    (should (equal "1.10.0" (romacs-release--newer "1.9.0" (concat tag "1.10.0"))))
    (dolist (version '("1.9.0" "1.8.9" "1.10.0-rc.1" "1.10.0/extra"))
      (should-not (romacs-release--newer "1.9.0" (concat tag version))))))

(ert-deftest romacs-landing-owns-keys-with-independent-evil ()
  (require 'evil)
  (let ((original romacs-editing-style)
        (user-emacs-directory (make-temp-file "landing-evil" t)))
    (unwind-protect
        (progn
          (romacs-set-editing-style 'emacs)
          (evil-mode 1)
          (dotimes (_ 2)
            (romacs-landing-tests--visit
             (lambda ()
               (dolist (key '("V" "H" "E"))
                 (should-not (bound-and-true-p evil-local-mode))
                 (dolist (motion '("h" "e" "v"))
                   (should-not (memq (key-binding motion)
                                     '(romacs-landing-use-vim romacs-landing-use-hybrid
                                       romacs-landing-use-emacs))))
                 (should (eq (key-binding "q") 'quit-window))
                 (execute-kbd-macro key))
               (should (eq romacs-editing-style 'emacs))
               (should (bound-and-true-p evil-mode))))))
      (romacs-set-editing-style original)
      (evil-mode -1)
      (delete-directory user-emacs-directory t))))

(ert-deftest romacs-landing-switches-and-saves-in-one-step ()
  (let ((original romacs-editing-style)
        (user-emacs-directory (make-temp-file "landing-style" t)))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (pcase-dolist (`(,key ,style) '(("V" vim) ("H" hybrid) ("E" emacs)))
             (execute-kbd-macro key)
             (should (eq romacs-editing-style style))
             (should (eq (romacs-editing-style--read) style))
             (should (eq (key-binding " ") (if (eq style 'emacs)
                                               #'scroll-up-command 'romacs-evil-leader)))
             (unless (eq style 'emacs)
               (should (eq (key-binding " ff") #'find-file))
               (should (eq (key-binding "p") #'romacs-page-up))
               ;; A page's keys, after its own letters.
               (pcase-dolist (`(,key . ,command) '(("$" . romacs-page-section-last) ("G" . romacs-page-last)
                                                   ("j" . romacs-page-down) ("l" . library-ui)))
                 (should (eq (key-binding key) command))))
             (with-current-buffer "*scratch*"
               (should (eq (key-binding "i") (if (eq style 'emacs) #'self-insert-command 'evil-insert)))))))
      (romacs-set-editing-style original)
      (delete-directory user-emacs-directory t))))

(ert-deftest romacs-landing-follows-session-changes-and-keeps-local-bindings ()
  (let ((original romacs-editing-style))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (local-set-key (kbd "z") #'ignore)
           (dolist (style '(vim emacs))
             (romacs-set-editing-style style)
             (romacs-landing--refresh-style)
             (should (eq (key-binding "z") #'ignore))
             (should (eq (cadr romacs-landing--drawn) style))
             (should (eq (key-binding " ") (if (eq style 'emacs)
                                               #'scroll-up-command 'romacs-evil-leader))))))
      (romacs-set-editing-style original))))

(ert-deftest romacs-landing-buttons-apply-without-a-preview ()
  (let ((original romacs-editing-style)
        (user-emacs-directory (make-temp-file "landing-click" t)))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (pcase-dolist (`(,name ,style) '(("Vim" vim) ("Hybrid" hybrid) ("Emacs" emacs)))
             (execute-kbd-macro "k")
             (goto-char (point-min))
             (search-forward name)
             (backward-char)
             (romacs-page-open)
             (should (eq romacs-editing-style style))
             (should (eq (romacs-editing-style--read) style))
             (should-not (assq 'styles (romacs-page-items))))))
      (romacs-set-editing-style original)
      (delete-directory user-emacs-directory t))))

(ert-deftest romacs-landing-failed-save-leaves-active-style-and-map-intact ()
  (let ((original romacs-editing-style)
        (user-emacs-directory (make-temp-file "landing-failure" t)))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (romacs-landing-use-emacs)
           (let ((before (buffer-string)))
             (cl-letf (((symbol-function 'rename-file) (lambda (&rest _) (error "Read-only preference"))))
               (should-error (romacs-landing-use-vim)))
             (should (eq romacs-editing-style 'emacs))
             (should (eq (romacs-editing-style--read) 'emacs))
             (should (eq (key-binding " ") #'scroll-up-command))
             (should (equal (buffer-string) before)))))
      (romacs-set-editing-style original)
      (delete-directory user-emacs-directory t))))

(ert-deftest romacs-landing-cards-fit-and-mark-only-the-applied-style ()
  (romacs-landing-tests--visit
   (lambda ()
     (execute-kbd-macro "k")
     (dolist (style '(emacs vim hybrid))
       (let ((romacs-editing-style style))
         (romacs-landing--draw)
         (let* ((items (romacs-page-items))
                (choices (seq-filter (lambda (item) (eq (car item) 'styles)) items))
                (active (seq-filter (lambda (item) (string-prefix-p "✓" (nth 2 item))) choices)))
           (should (= (length choices) 3))
           (should (= (length active) 1))
           (should (eq (cadar active) (nth 2 (assq style romacs-landing--styles))))
           (should (= 2 (cl-count "Experimental" choices :key (lambda (item) (nth 3 item)) :test #'equal)))))))))

(ert-deftest romacs-landing-live-menu-hint-and-workspace-shortcuts ()
  (let ((was-on romacs-mode-menu-mode))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (dolist (key '("C-;" "C-c l"))
             (let ((romacs-mode-menu-key key))
               (romacs-mode-menu-mode 1)
               (romacs-landing--refresh-style)
               (should (string-match-p (regexp-quote (concat key " All keys"))
                                       (buffer-string)))))
           (should (eq (key-binding "f") #'find-file))
           (should (eq (key-binding "o") #'project-switch-project))
           (should (eq (key-binding "a") 'romacs-agent-start))
           (should (eq (key-binding "t") #'romacs-tutorial))
           (should-error (insert "oops") :type 'buffer-read-only)))
      (romacs-mode-menu-mode (if was-on 1 -1)))))

(ert-deftest romacs-landing-remaps-page-actions ()
  (romacs-landing-tests--visit
   (lambda ()
     (let (clicked)
       (local-set-key [remap find-file] (lambda () (interactive) (setq clicked t)))
       (romacs-landing-tests--at 'find-file)
       (romacs-page-open)
       (should clicked)))))

(ert-deftest romacs-landing-button-targets-its-own-pane ()
  (romacs-landing-tests--visit
   (lambda ()
     (let* ((pane (selected-window))
            (other (split-window-below))
            (pos (romacs-landing-tests--at 'find-file))
            target)
       (local-set-key [remap find-file] (lambda () (interactive) (setq target (selected-window))))
       (set-window-buffer other "*scratch*")
       (select-window other)
       (romacs-page-open-clicked (list 'mouse-1 (list pane pos '(0 . 0) 0)))
       (should (eq target pane))))))

(ert-deftest romacs-landing-first-draw-uses-the-style-at-display-time ()
  (let ((original romacs-editing-style))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (romacs-set-editing-style 'vim)
           (setq romacs-landing--drawn nil)
           (romacs-landing--draw)
           (should (eq (key-binding " ") 'romacs-evil-leader))))
      (romacs-set-editing-style original))))

(ert-deftest romacs-landing-follows-style-and-menu-changes-in-other-panes ()
  (let ((original romacs-editing-style)
        (was-on romacs-mode-menu-mode))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (let ((pane (selected-window))
                 (other (split-window-below)))
             (set-window-buffer other "*scratch*")
             (select-window other)
             (romacs-set-editing-style 'vim)
             (let ((romacs-mode-menu-key "C-c l"))
               (romacs-mode-menu-mode 1)
               (run-hooks 'post-command-hook)
               (should (eq other (selected-window)))
               (with-current-buffer (window-buffer pane)
                 (should (eq (key-binding " ") 'romacs-evil-leader))
                 (should (string-match-p "C-c l All keys" (buffer-string)))))
             (select-window pane))))
      (romacs-set-editing-style original)
      (romacs-mode-menu-mode (if was-on 1 -1)))))

(ert-deftest romacs-landing-centres-the-shared-launcher-in-unequal-panes ()
  (romacs-landing-tests--visit
   (lambda ()
     (let* ((other (split-window-right (/ (window-body-width) 3)))
            (extra (- (window-body-width other) (window-body-width))))
       (dotimes (_ 2)
         (romacs-landing--draw)
         (should (= (car (window-margins other)) (/ extra 2))))
       (delete-other-windows other)
       (romacs-landing--draw)
       (should-not (car (window-margins other)))))))

;; Defects: a window too small to split for the margins that centre the page;
;; what lets it, left in a window with another buffer, or in a split's new one.
(ert-deftest romacs-landing-lets-a-window-with-margins-split ()
  (let ((other (generate-new-buffer "other")))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (let ((wide (split-window-right 12)))
             (romacs-landing--draw)
             (should (> (* 2 (car (window-margins wide))) (/ (window-total-width wide) 2)))
             (let ((page (current-buffer)) (new (split-window-right nil wide)))
               ;; As redisplay says it, which batch has none of.
               (cl-flet ((show (window buffer)
                           (set-window-buffer window buffer)
                           (with-current-buffer page (run-hook-with-args 'window-buffer-change-functions window)))
                         (free (window) (window-parameter window 'min-margins)))
                 (show new other)
                 (should-not (free new))
                 (delete-window new)
                 (show wide page)
                 (should (free wide))
                 (show wide other)
                 (should-not (free wide))
                 (show wide page)
                 (should (free wide))
                 ;; The page is killed.
                 (romacs-landing--cleanup)
                 (should-not (free wide)))))))
      (kill-buffer other))))

;; Defect: the page moves, or changes, as the styles open in a window that two
;; shortcuts to a row were too high for; a page narrower than it has to be.
(ert-deftest romacs-landing-is-no-wider-than-leaves-the-styles-room ()
  (romacs-landing-tests--visit
   (lambda ()
     (cl-letf (((symbol-function 'frame-char-width) (lambda (&rest _) 10))
               ;; Four to a row from 830 pixels on.
               ((symbol-function 'romacs-landing--across) (lambda (room _) (if (>= room 830) 4 2))))
       (cl-flet ((columns (n &rest heights) (romacs-landing--columns n (* 10 n) heights)))
         (dolist (case '((60 982 60) (76 982 67) (84 982 67) (87 982 87) (84 1142 75) (84 1217 81) (84 1363 84)
                         ;; Too low for any.
                         (84 862 84)))
           (should (= (columns (car case) (cadr case)) (nth 2 case))))
         ;; Of two windows, the lowest that it can fit in.
         (should (= (columns 84 862 982) 67))
         (should (= (columns 84 1100 982) 67)))))))

(ert-deftest romacs-landing-respects-existing-pane-margins ()
  (romacs-landing-tests--visit
   (lambda ()
     (let ((other (split-window-right (/ (window-body-width) 3))))
       (set-window-margins other 3 2)
       (romacs-landing--draw)
       (should (> (car (window-margins other)) 3))
       (delete-other-windows other)
       (romacs-landing--draw)
       (should (equal (window-margins other) '(3 . 2)))
       (set-window-margins other 5 1)
       (romacs-landing--draw)
       (should (equal (window-margins other) '(5 . 1)))))))

(ert-deftest romacs-landing-removes-inherited-padding-after-a-split ()
  (romacs-landing-tests--visit
   (lambda ()
     (let ((other (split-window-right (/ (window-body-width) 3))))
       (set-window-margins other 2 1)
       (romacs-landing--draw)
       (select-window other)
       (let ((child (split-window-below)))
         (should (> (car (window-margins child)) 2))
         (romacs-landing--draw)
         (delete-other-windows child)
         (romacs-landing--draw)
         (should (equal (window-margins child) '(2 . 1))))))))

(ert-deftest romacs-landing-split-ignores-an-unrelated-matching-margin ()
  (romacs-landing-tests--visit
   (lambda ()
     (let* ((other (split-window-right (- (/ (window-body-width) 2) 2)))
            (left (- (window-body-width other) (window-body-width))))
       (set-window-margins nil left 0)
       (romacs-landing--draw)
       (should (= (car (window-margins other)) left))
       (let ((child (split-window-right)))
         (romacs-landing--draw)
         (delete-other-windows child)
         (romacs-landing--draw)
         (should (= (or (car (window-margins child)) 0) left)))))))

;; Defect: the padding taken for the user's own margins, and doubled, as the
;; windows change twice before the page is drawn.
(ert-deftest romacs-landing-removes-inherited-padding-of-a-window-that-grew ()
  (romacs-landing-tests--visit
   (lambda ()
     (let ((other (split-window-right 30)))
       (romacs-landing--draw)
       (should (car (window-margins other)))
       (delete-other-windows other)
       (let ((child (split-window-right -30 other)))
         (dolist (_ '(1 2))
           (romacs-landing--draw)
           (should-not (car (window-margins child)))))))))

;; Defect: a column lost at each split, as the odd one, in the right margin
;; alone, was taken for the user's: a margin of 0 is told as nil.
(ert-deftest romacs-landing-is-as-wide-after-each-split ()
  (dolist (own '((nil) (nil . 1) (1)))
    (romacs-landing-tests--visit
     (lambda ()
       (delete-other-windows)
       (set-window-margins nil (car own) (cdr own))
       (romacs-landing--draw)
       (let ((width (window-body-width)) (odd nil))
         (dotimes (_ 3)
           (let ((new (split-window-right)))
             (dotimes (_ 2) (romacs-landing--draw))
             (dolist (window (list (selected-window) new))
               (when (equal (window-margins window) '(nil . 1)) (setq odd t)))
             (select-window new)
             (delete-other-windows)
             (dotimes (_ 2) (romacs-landing--draw))
             (should (equal (window-margins) own))
             (should (= (window-body-width) width))))
         (when (equal own '(nil)) (should odd)))))))

(ert-deftest romacs-landing-changing-pane-order-does-not-redraw-the-mark ()
  (romacs-landing-tests--visit
   (lambda ()
     (let ((other (split-window-below)))
       (romacs-landing--draw)
       (select-window other)
       (goto-char (+ (point-min) 3))
       (romacs-landing--refresh-style)
       (should (= (point) (+ (point-min) 3)))))))

(ert-deftest romacs-landing-offers-an-agent-before-files ()
  (romacs-landing-tests--visit
   (lambda ()
     (goto-char (point-min))
     (romacs-landing-tests--at 'romacs-agent-start)
     (dolist (command '(find-file project-switch-project))
       (should (text-property-any (point) (point-max) 'romacs-page-action command))))))

(ert-deftest romacs-landing-keeps-each-panes-focused-button ()
  (romacs-landing-tests--visit
   (lambda ()
     (let ((first (selected-window))
           (second (split-window-below)))
       (romacs-landing-tests--at 'project-switch-project)
       (select-window second)
       (romacs-landing-tests--at 'find-file)
       (local-set-key (kbd "z") #'ignore)
       (romacs-landing--refresh-style)
       (should (eq second (selected-window)))
       (should (eq (get-text-property (window-point second) 'romacs-page-action)
                   'find-file))
       (select-window first)
       (should (eq (get-text-property (point) 'romacs-page-action)
                   'project-switch-project))))))

;; Defect: the picture changes as the key styles open or another pane is selected.
(ert-deftest romacs-landing-picks-its-picture-by-the-windows-alone ()
  (romacs-landing-tests--visit
   (lambda ()
     (let ((panes (list (selected-window) (split-window-right))) (high 0))
       (cl-letf (((symbol-function 'display-images-p) #'always)
                 ((symbol-function 'window-body-height) (lambda (&rest _) high)))
         (cl-flet ((picture () (romacs-landing--draw)
                     (plist-get (cdr (get-text-property (text-property-not-all (point-min) (point-max) 'display nil) 'display)) :file)))
           (dolist (size (number-sequence 10 60))
             (setq high size romacs-landing--show-styles nil)
             (let ((before (picture)))
               (dolist (pane panes)
                 (select-window pane)
                 (dolist (styles '(t nil))
                   (setq romacs-landing--show-styles styles)
                   (should (equal (picture) before))))))
           (setq high 1000)
           (let ((low (picture)))
             (setq high 1300)
             (should-not (equal (picture) low)))))))))

(defun romacs-landing-tests--scrolled (window)
  "The start of WINDOW and the pixels it is scrolled by."
  (list (window-start window) (window-vscroll window t)))

;; Defects: the panorama gone, or the styles out of sight, as they open in a low
;; window; another place of the page as they close than before.
(ert-deftest romacs-landing-scrolls-by-what-the-styles-need ()
  (romacs-landing-tests--visit
   (lambda ()
     (romacs-landing--draw)
     (let ((window (selected-window)) (low (romacs-page--find '(look romacs-landing-core))))
       (dolist (before (list (list (point-min) 0) (list low 0)))
         (set-window-point window low)
         (set-window-start window (car before) t)
         (romacs-landing-key-style)
         (let ((over (- (cdr (window-text-pixel-size nil (point-min) romacs-landing--end)) (window-body-height nil t))))
           (should (> over 0))
           (should (equal (romacs-landing-tests--scrolled window) (list (point-min) over))))
         (romacs-landing-key-style)
         (should (equal (romacs-landing-tests--scrolled window) before))
         (should (= (window-point window) low)))))))

;; Defects: a sliver of the styles in a pane that is not selected; what is
;; selected there out of sight for them; a scroll of the user's undone.
(ert-deftest romacs-landing-makes-room-for-the-styles-in-every-pane ()
  (romacs-landing-tests--visit
   (lambda ()
     (let* ((first (selected-window)) (second (split-window-right)) (high 1000) (last (romacs-page--find '(look romacs-landing-core))))
       (cl-letf (((symbol-function 'window-body-height) (lambda (&rest _) high)))
         (romacs-landing--draw)
         (setq high (- (cdr (window-text-pixel-size nil (point-min) (point-max))) 2))
         (cl-flet ((now () (romacs-landing-tests--scrolled second)))
           (set-window-point second last)
           (romacs-landing-key-style)
           (should (> (cadr (now)) 0))
           (should (equal (now) (romacs-landing-tests--scrolled first)))
           (romacs-landing-key-style)
           (should (equal (now) (list (point-min) 0)))
           (should (= (window-point second) last))
           ;; Scrolled on by the user while they show.
           (romacs-landing-key-style)
           (set-window-start second last t)
           (romacs-landing-key-style)
           (should (equal (car (now)) last))
           ;; So low that its first item would go.
           (set-window-start second (point-min) t)
           (set-window-vscroll second 0 t)
           (set-window-point second (romacs-page--find '(open romacs-agent-start)))
           (setq high 6)
           (romacs-landing-key-style)
           (should (equal (now) (list (point-min) 0)))))))))

;; Defect: a pane just split off starts partway down the page, where the display
;; scrolled it while its margins were another's.
(ert-deftest romacs-landing-starts-a-new-pane-at-the-top ()
  (romacs-landing-tests--visit
   (lambda ()
     (romacs-landing--draw)
     (let ((old (selected-window)) (new (split-window-right)) (low (romacs-page--find '(open romacs-agent-start))))
       (dolist (window (list old new)) (set-window-start window low t))
       (romacs-landing--draw)
       (should (equal (romacs-landing-tests--scrolled new) (list (point-min) 0)))
       (should (= (window-start old) low))))))

;; Defect: a page that fits stays scrolled in the pane where the styles were
;; opened, once another closes them.
(ert-deftest romacs-landing-is-at-its-top-again-in-every-pane ()
  (romacs-landing-tests--visit
   (lambda ()
     (let* ((panes (list (selected-window) (split-window-right))) (high 1000))
       (cl-letf (((symbol-function 'window-body-height) (lambda (&rest _) high)))
         (romacs-landing--draw)
         (setq high (cdr (window-text-pixel-size nil (point-min) (point-max))))
         (romacs-landing-key-style)
         (should (> (window-vscroll (car panes) t) 0))
         (select-window (cadr panes))
         (romacs-landing-key-style)
         (dolist (pane panes)
           (should (equal (romacs-landing-tests--scrolled pane) (list (point-min) 0)))))))))

;; Defect: an empty foot under a page that still does not fit, after a zoom.
(ert-deftest romacs-landing-is-scrolled-by-no-more-than-it-lacks ()
  (romacs-landing-tests--visit
   (lambda ()
     (let ((high 1000))
       (cl-letf (((symbol-function 'window-body-height) (lambda (&rest _) high)))
         (romacs-landing--draw)
         (setq high (- (cdr (window-text-pixel-size nil (point-min) (point-max))) 2))
         (dolist (scroll '((9 . 2) (1 . 1)))
           (set-window-vscroll nil (car scroll) t)
           (romacs-landing--draw)
           (should (equal (romacs-landing-tests--scrolled nil) (list (point-min) (cdr scroll))))))))))

;; Defect: the panorama stays away after a zoom in and out, for which the
;; display scrolled to the selected style.
(ert-deftest romacs-landing-is-at-its-top-again-once-it-fits ()
  (romacs-landing-tests--visit
   (lambda ()
     (let ((high 1000))
       (cl-letf (((symbol-function 'window-body-height) (lambda (&rest _) high)))
         (romacs-landing-key-style)
         (setq high 10)
         (romacs-landing--draw)
         (let ((scrolled (list (romacs-page--find '(open romacs-agent-start)) 0)))
           (set-window-start nil (car scrolled) t)
           (romacs-landing--draw)
           (should (equal (romacs-landing-tests--scrolled nil) scrolled)))
         (setq high 1000)
         (romacs-landing--draw)
         (should (equal (romacs-landing-tests--scrolled nil) (list (point-min) 0))))))))

;; Defect: icons turned off stayed on the page, and on one opened after that.
(ert-deftest romacs-landing-shows-icons-only-while-they-are-on ()
  (let ((romacs-icons--font t) (on romacs-icons-mode))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (let ((icons (lambda () (how-many "[\xE000-\xF8FF\xF0000-\xFFFFD]" (point-min) (point-max)))) (shown nil))
             (romacs-icons-mode 1)
             (setq shown (funcall icons))
             (should (> shown 10))
             (romacs-icons-mode -1)
             (should (= (funcall icons) 0))
             (romacs-landing--draw)
             (should (= (funcall icons) 0))
             (romacs-icons-mode 1)
             (should (= (funcall icons) shown)))))
      (romacs-icons-mode (if on 1 -1)))))

;; Defect: a key cut off with the end of a long name.
(ert-deftest romacs-landing-keeps-the-key-of-a-long-name-whole ()
  (romacs-landing-tests--visit
   (lambda ()
     (local-set-key (kbd "C-c C-x C-l") #'forward-word)
     (push (list nil 'forward-word (make-string 60 ?a) 'live 'romacs-ui-hue-3) romacs-landing--pins)
     (romacs-landing--draw)
     (should (string-match-p "a… C-c C-x C-l" (buffer-string))))))

;; Defects: point taken to the start of its button, or to another button of the
;; same command, when the page is drawn anew.
(ert-deftest romacs-landing-keeps-each-panes-place-through-a-zoom ()
  (romacs-landing-tests--visit
   (lambda ()
     (push '(nil romacs-landing-use-vim "Vim" live romacs-ui-hue-3) romacs-landing--pins)
     (setq romacs-landing--show-styles t)
     (romacs-landing--draw)
     (let ((second (split-window-below)) (places '((open find-file) (styles romacs-landing-use-vim))))
       (cl-flet ((places () (mapcar (lambda (window)
                                      (list (romacs-page-selected-name window) (- (window-point window) (save-excursion (goto-char (window-point window)) (romacs-page-selected)))))
                                    (list (selected-window) second))))
         (set-window-point nil (+ 3 (romacs-page--find (car places))))
         (set-window-point second (+ 2 (romacs-page--find (cadr places))))
         (should (equal (places) `((,(car places) 3) (,(cadr places) 2))))
         (dolist (zoom '(2 0))
           (text-scale-set zoom)
           (should (equal (places) `((,(car places) 3) (,(cadr places) 2))))))))))

(ert-deftest romacs-landing-preserves-button-focus-when-bindings-change ()
  (romacs-landing-tests--visit
   (lambda ()
     (romacs-landing-tests--at 'project-switch-project)
     (should (romacs-page-selected))
     (local-set-key (kbd "z") #'ignore)
     (romacs-landing--refresh-style)
     (should (eq (get-text-property (romacs-page-selected) 'romacs-page-action) 'project-switch-project)))))

(ert-deftest romacs-landing-expanded-menu-applies-style ()
  (let ((original romacs-editing-style)
        (user-emacs-directory (make-temp-file "landing-keys" t))
        (keymap-popup-backend (lambda () (plist-put (keymap-popup-backend-side-window) :title t))))
    (unwind-protect
        (romacs-landing-tests--visit
         (lambda ()
           (romacs-landing-use-emacs)
           (romacs-mode-menu)
           (with-current-buffer (keymap-popup--popup-buffer)
             (dolist (label '("Workspace" "Open file" "Editing style" "Experimental" "Add shortcut" "Close"))
               (should (string-match-p label (buffer-string)))))
           (execute-kbd-macro "V")
           (should-not (keymap-popup--popup-buffer))
           (should (eq romacs-editing-style 'vim))
           (should (eq (romacs-editing-style--read) 'vim))
           (should (eq (key-binding " ff") #'find-file))
           (romacs-mode-menu)
           (execute-kbd-macro "E")
           (should (eq (key-binding " ") #'scroll-up-command)))
         'romacs-startup-screen-close)
      (keymap-popup-dismiss)
      (romacs-set-editing-style original)
      (delete-directory user-emacs-directory t))))

(ert-deftest romacs-landing-keeps-edits-in-separate-unsent-drafts ()
  (let (draft)
    (romacs-landing-tests--visit
     (lambda ()
       (romacs-page-open 'prompts 'galaxies)
       (setq draft (alist-get 'galaxies romacs-landing--drafts))
       (with-current-buffer draft
         (should (string-match-p "Python" (buffer-string)))
         (should (eq (local-key-binding [mouse-1]) #'mouse-set-point))
         (insert " with a time slider"))
       (romacs-page-open 'prompts 'city)
       (should-not (romacs-input-visible-p (romacs-input-buffer-session draft)))
       (with-current-buffer (alist-get 'city romacs-landing--drafts)
         (should (string-match-p "JavaScript" (buffer-string)))
         (romacs-input-session-dismiss))
       (romacs-page-open 'prompts 'galaxies)
       (with-current-buffer (alist-get 'galaxies romacs-landing--drafts)
         (should (string-suffix-p " with a time slider" (buffer-string)))
         (undo-boundary)
         (undo 1)
         (should (equal (buffer-string) (nth 4 (assq 'galaxies romacs-landing--prompts))))
         (romacs-input-session-dismiss))))
    (should-not (buffer-live-p draft))))

(provide 'romacs-landing-tests)
;;; romacs-landing-tests.el ends here
