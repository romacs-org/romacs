;;; no-gnu-affiliation-tests.el --- Romacs reports bugs and presents itself as Romacs  -*- lexical-binding: t -*-

;; Romacs is not a GNU or FSF project (LISP-NO-GNU-BUG-ADDRESS): its bug
;; commands do not mail GNU's list, its help keys do not advertise GNU or
;; FSF manuals, its version names Romacs, and its one startup screen is the
;; *Romacs* landing.

(require 'ert)
(require 'emacsbug)
(require 'cl-lib)

(defmacro no-gnu-affiliation-tests--opens-tracker (&rest body)
  "Check that BODY opens the Romacs issue tracker, asks nothing, mails nothing."
  `(let ((report-emacs-bug-address "") opened)
     (cl-letf (((symbol-function 'compose-mail)
                (lambda (&rest _) (ert-fail "composed mail")))
               ((symbol-function 'read-string)
                (lambda (&rest _) (ert-fail "asked for a subject")))
               ((symbol-function 'browse-url)
                (lambda (url &rest _) (push url opened))))
       ,@body
       (should (equal opened (list romacs-bug-url))))))

(ert-deftest no-gnu-affiliation-bug-report-opens-tracker ()
  "With no bug address, the bug commands open the issue tracker, asking nothing."
  (dolist (command '(romacs-report-bug romacs-submit-patch))
    (no-gnu-affiliation-tests--opens-tracker (call-interactively command))))

;; The libraries that keep a bug command of their own, and that command.
(defconst no-gnu-affiliation-tests--mode-commands
  '((cc-mode . c-submit-bug-report) (ps-mode . ps-mode-submit-bug-report)
    (vera-mode . vera-submit-bug-report) (reftex . reftex-report-bug)
    (ediff-util . ediff-submit-report) (org . org-submit-bug-report)
    (simula . simula-submit-bug-report) (octave . octave-submit-bug-report)))

(ert-deftest no-gnu-affiliation-mode-bug-commands ()
  "A bundled mode's bug command is Romacs's, not mail to a GNU list."
  (pcase-dolist (`(,library . ,command) no-gnu-affiliation-tests--mode-commands)
    (ert-info ((symbol-name command))
      (require library)
      (should (commandp command))
      (no-gnu-affiliation-tests--opens-tracker (call-interactively command)))))

(ert-deftest no-gnu-affiliation-bug-mail-to-own-address ()
  "With an address set, the bug commands compose mail to it, and only it."
  (let ((report-emacs-bug-address "bugs@example.org")
        (mail-user-agent 'message-user-agent)
        (patch (make-temp-file "patch" nil ".diff" "+++ b/lisp/help/help.el\n")))
    (unwind-protect
        (dolist (compose (list (lambda () (romacs-report-bug "topic"))
                               (lambda () (romacs-submit-patch "topic" patch))))
          (save-window-excursion
            (funcall compose)
            (should (derived-mode-p 'message-mode))
            (should (equal (message-fetch-field "To") "bugs@example.org"))
            (should (string-search "topic" (message-fetch-field "Subject")))
            (should-not (string-search "gnu.org" (buffer-string)))
            (set-buffer-modified-p nil)
            (kill-buffer)))
      (delete-file patch))))

(ert-deftest no-gnu-affiliation-built-in-package-bug ()
  "A built-in package is Romacs's own; an installed one has its maintainer."
  (require 'package)
  (no-gnu-affiliation-tests--opens-tracker
   (package-report-bug (package-desc-create :name 'org :dir 'builtin)))
  (let (to cc)
    (cl-letf (((symbol-function 'mail-position-on-field)
               (lambda (field &rest _) (should (equal field "CC"))))
              ((symbol-function 'reporter-submit-bug-report)
               (lambda (address _name _vars hook)
                 (setq to address)
                 (with-temp-buffer
                   (funcall hook)
                   (setq cc (buffer-string))))))
      (package-report-bug
       (package-desc-create
        :name 'other :dir nil
        :extras '((:maintainers ("A" . "a@example.org") ("B" . "b@example.org")))))
      (should (equal to "a@example.org"))
      (should (string-search "b@example.org" cc))
      (package-report-bug
       (package-desc-create
        :name 'one :dir nil :extras '((:maintainer "A" . "a@example.org"))))
      (should (equal to "a@example.org"))
      (should (equal cc "")))))

(ert-deftest no-gnu-affiliation-org-autoload ()
  "Romacs's Org bug command is an autoload, which an installed Org's replaces."
  (with-temp-buffer
    (insert-file-contents (locate-library "loaddefs.el" t))
    (should (search-forward "(autoload 'org-submit-bug-report \"org\"" nil t))
    (should-not (search-forward "(defalias 'org-submit-bug-report" nil t))))

(ert-deftest no-gnu-affiliation-library-bug ()
  "`lm-report-bug' mails a package's maintainer, never a Romacs file's upstream."
  (with-temp-buffer
    (insert ";;; a.el --- a\n;; Maintainer: emacs-devel@gnu.org\n"
            ";; This file is part of Romacs.\n;;; Code:\n")
    (no-gnu-affiliation-tests--opens-tracker (call-interactively #'lm-report-bug)))
  (with-temp-buffer
    (insert ";;; c.el --- c\n;; Maintainer: C <c@example.org>\n;;; Code:\n")
    (setq buffer-file-name (expand-file-name "c.el" lisp-directory))
    (unwind-protect
        (no-gnu-affiliation-tests--opens-tracker
         (call-interactively #'lm-report-bug))
      (setq buffer-file-name nil)
      (set-buffer-modified-p nil)))
  (with-temp-buffer
    (insert ";;; b.el --- b\n;; Maintainer: B <b@example.org>\n;;; Code:\n")
    (let (to)
      (cl-letf (((symbol-function 'compose-mail)
                 (lambda (address &rest _) (setq to address))))
        (lm-report-bug "topic"))
      (should (equal to "B <b@example.org>")))))

(ert-deftest no-gnu-affiliation-help-keys ()
  "Help keys and commands for GNU's pages and documents are gone."
  (dolist (key '("g" "RET" "C-t" "C-p" "C-d" "n" "C-n" "C-f" "C-e"))
    (should-not (keymap-lookup help-map key)))
  (dolist (command '(view-emacs-news view-emacs-todo view-emacs-problems
                     view-emacs-debugging view-emacs-FAQ view-order-manuals
                     view-external-packages doc-file-to-man doc-file-to-info
                     describe-gnu-project info-emacs-manual info-emacs-bug
                     emacs-news-mode emacs-authors-mode))
    (should-not (fboundp command))))

(ert-deftest no-gnu-affiliation-help-screen ()
  "The help screen names only commands that exist, and no GNU FAQ or news."
  (let (text (start 0))
    (cl-letf (((symbol-function 'help--help-screen)
               (lambda (_line help-text &rest _) (setq text help-text))))
      (help-for-help))
    (should (string-search "Where to get Romacs" text))
    (should-not (string-match-p "FAQ\\|News" text))
    (while (string-match "\\\\\\[\\([^]]+\\)\\]" text start)
      (setq start (match-end 0))
      (should (commandp (intern (match-string 1 text)))))
    (should (> start 0))))

(ert-deftest no-gnu-affiliation-org-html-creator ()
  "Org's HTML creator credit names Romacs and keeps Org mode's."
  (require 'ox-html)
  (let ((creator (eval (car (get 'org-html-creator-string 'standard-value)) t)))
    (should (string-search romacs-project-url creator))
    (should (string-search "Org</a> mode" creator))
    (should-not (string-search "gnu.org" creator))))

(ert-deftest no-gnu-affiliation-org-export-creator ()
  "Org's export creator and iCalendar product names are Romacs."
  (require 'ox-icalendar)
  (should (string-prefix-p
           (format "Romacs %s " (romacs-version))
           (eval (car (get 'org-export-creator-string 'standard-value)) t)))
  (should (string-search
           "//Romacs with Org mode//EN"
           (org-icalendar--vcalendar "name" "owner" "UTC" "" nil ""))))

(ert-deftest no-gnu-affiliation-version-string ()
  "The version string names the Romacs release and nothing else."
  (should (string-match-p "\\`[0-9]+\\.[0-9]+\\.[0-9]+" (romacs-version)))
  (should (equal (version)
                 (format "Romacs %s (Lisp %s, %s)" (romacs-version) emacs-version
                         system-configuration))))

(ert-deftest no-gnu-affiliation-startup-screens ()
  "GNU's splash and About screens, their commands, keymap and help key are
gone; the echo area says nothing at startup."
  (dolist (name '(about-emacs display-about-screen display-splash-screen
                              display-startup-screen exit-splash-screen
                              fancy-startup-screen))
    (should-not (fboundp name)))
  (should-not (boundp 'splash-screen-keymap))
  (should-not (keymap-lookup help-map "C-a"))
  (should-not (startup-echo-area-message)))

(ert-deftest no-gnu-affiliation-landing-show ()
  "`romacs-landing-show' shows the *Romacs* startup screen, beside the
selected window when CONCISE."
  (require 'romacs-landing)
  (dolist (concise '(nil t))
    (let (shown)
      (cl-letf (((symbol-function 'romacs-gui-loadup-startup-buffer) #'identity)
                ((symbol-function 'romacs-gui-loadup-startup-screen)
                 (lambda (buffer concise) (setq shown (list buffer concise)))))
        (romacs-landing-show concise))
      (should (equal shown (list "*Romacs*" concise))))))

(ert-deftest no-gnu-affiliation-landing-tutorial ()
  "`t' on the landing opens the tutorial."
  (require 'romacs-landing)
  (should (eq (keymap-lookup romacs-landing-map "t") #'romacs-tutorial)))

;; Commands whose name says Emacs without naming this program: the editing
;; style, and Org's links that open inside the session.
(defconst no-gnu-affiliation-tests--kept-names "\\`evil-\\|\\`org-")

(ert-deftest no-gnu-affiliation-command-names ()
  "M-x suggests no command named for Emacs or GNU, and the old names still run."
  (load "romacs-bundled-autoloads" nil t)
  (let (named)
    (mapatoms
     (lambda (symbol)
       (let ((name (symbol-name symbol)))
         (when (and (commandp symbol)
                    (string-match-p "\\(?:\\`\\|-\\)\\(?:emacs\\|gnu\\)\\(?:-\\|\\'\\)" name)
                    (not (string-match-p no-gnu-affiliation-tests--kept-names name))
                    (not (get symbol 'completion-predicate)))
           (push symbol named)))))
    (should-not named))
  (pcase-dolist (`(,new . ,old) '((romacs-lisp-mode . emacs-lisp-mode)
                                  (romacs-quit . save-buffers-kill-emacs)
                                  (romacs-report-bug . report-emacs-bug)
                                  (romacs-submit-patch . submit-emacs-patch)))
    (should (commandp new))
    (should-not (get new 'completion-predicate))
    (should (eq (indirect-function new) (indirect-function old)))
    (let ((shown (car (read-extended-command--affixation (list (symbol-name new))))))
      (should-not (string-search (symbol-name old) (nth 2 shown))))))

;;; no-gnu-affiliation-tests.el ends here
