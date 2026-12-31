;;; nix-tools.el --- Nix builds, flakes, search and REPL  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Copyright (C) 2026  Thanos Apollo
;; Copyright (C) 2015-2023  The nix-mode contributors
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; `nix-build', `nix-log', `nix-search', `nix-edit' and the operations of
;; the `nix-flake' popup each run Nix in a compilation buffer, which owns
;; its errors, its cancellation (`kill-compilation'), a second run of the
;; same command and `revert-buffer'.  `nix-repl' and `nix-flake-run' are
;; terminals, so Nix's own completion and history and any program work.
;; Adapted from the nix-commands, nix-flake and nix-repl libraries of
;; Thanos Apollo's nix-mode package.  The `nix' group is in nix-mode.el.

;;; Code:

(require 'compile)
(require 'keymap-popup)
(require 'romacs-menu-registry)

(autoload 'romacs-term-run-command "romacs-term-compat")
(declare-function romacs-term-run-command "romacs-term-compat" (name program &rest args))
(autoload 'romacs-term-running-p "romacs-term")
(declare-function romacs-term-running-p "romacs-term" ())

(defcustom nix-executable "nix"
  "The \"nix\" program."
  :type 'string
  :group 'nix)

(defcustom nix-build-executable "nix-build"
  "The \"nix-build\" program."
  :type 'string
  :group 'nix)

(defcustom nix-search-flake "nixpkgs"
  "Flake reference `nix-search' offers to search."
  :type 'string
  :group 'nix)

(defvar nix-file nil
  "Nix file this project builds from, or nil.
Meant for .dir-locals.el.  A relative name is looked up from
`default-directory' upwards; \"<nixpkgs>\" is a Nix search path.")
;;;###autoload (put 'nix-file 'safe-local-variable #'stringp)
(put 'nix-file 'safe-local-variable #'stringp)

;;; Running Nix

(define-derived-mode nix-compilation-mode compilation-mode "Nix"
  "Major mode for the output of Nix, with its errors as places to visit."
  :interactive nil
  :group 'nix
  ;; Alone: the shared rules take "at /FILE" whole for a file name.
  (setq-local compilation-error-regexp-alist
              '(("^ +at \\(/[^:\n]+\\):\\([0-9]+\\):\\([0-9]+\\):" 1 2 3))))

(defvar nix-tools--buffers nil
  "Alist from the name of a run to the (BUFFER . BUFFER-NAME) it was given.")

(defun nix-tools--buffer-name (name)
  "The name of the buffer for a run called NAME: its last one's, or a new one.
A buffer that was renamed or changed its mode since is a person's to keep."
  (pcase-let ((`(,buffer . ,given) (alist-get name nix-tools--buffers nil nil #'equal)))
    (if (and (buffer-live-p buffer)
             (equal (buffer-name buffer) given)
             (eq (buffer-local-value 'major-mode buffer) 'nix-compilation-mode))
        given
      (let ((new (generate-new-buffer (format "*%s*" name))))
        (setf (alist-get name nix-tools--buffers nil nil #'equal) (cons new (buffer-name new)))
        (buffer-name new)))))

(put 'nix-tools--run 'romacs-lint-cost '(process . "starts Nix"))
(defun nix-tools--run (name argv)
  "Run ARGV, a list of strings, in the compilation buffer for NAME.
Return the buffer."
  ;; To any other terminal Nix writes colours, which hide an error's place.
  (let ((compilation-environment (cons "TERM=dumb" compilation-environment)))
    (compilation-start (mapconcat #'shell-quote-argument argv " ")
                       'nix-compilation-mode (lambda (_mode) (nix-tools--buffer-name name)))))

;;; A Nix file and an attribute of it

(defun nix-tools--file-argument (file)
  "FILE as a Nix argument: absolute, unless it is a <search path>."
  (if (string-prefix-p "<" file) file
    (file-local-name (expand-file-name file))))

(defun nix-tools--above (name)
  "The nearest file NAME in `default-directory' or above it, or nil."
  (when-let* ((directory (locate-dominating-file default-directory name)))
    (expand-file-name name directory)))

(defun nix-tools--default-file ()
  "The Nix file to act on: `nix-file', the visited one, or default.nix.
Nil when there is none."
  (cond (nix-file (if (string-prefix-p "<" nix-file) nix-file
                    (or (nix-tools--above nix-file) (expand-file-name nix-file))))
        ((and buffer-file-name (derived-mode-p 'nix-mode)
              (not (equal (file-name-nondirectory buffer-file-name) "flake.nix")))
         buffer-file-name)
        (t (nix-tools--above "default.nix"))))

(defun nix-tools--read-attribute (prompt)
  "Read an attribute path with PROMPT; nil when it is empty."
  (let ((attribute (string-trim (read-string prompt))))
    (unless (string-empty-p attribute) attribute)))

(defun nix-tools--read-target ()
  "The file and the attribute a command acts on, asking for what is unknown."
  (let ((file (or (nix-tools--default-file)
                  (read-file-name "Nix file (default <nixpkgs>): " nil "<nixpkgs>"))))
    (list file (nix-tools--read-attribute
                (format "Attribute of %s (empty for the whole): " (abbreviate-file-name file))))))

(defun nix-tools--file-command (subcommand file attribute)
  "The argv of nix SUBCOMMAND on ATTRIBUTE, or nil, of FILE."
  `(,nix-executable ,subcommand "-f" ,(nix-tools--file-argument file)
                    ,@(and attribute (list "--" attribute))))

;;;###autoload
(defun nix-build (file &optional attribute)
  "Build FILE, or only its ATTRIBUTE, with nix-build."
  (interactive (nix-tools--read-target))
  (nix-tools--run "nix-build" `(,nix-build-executable ,(nix-tools--file-argument file)
                                                      ,@(and attribute (list "-A" attribute)))))

;;;###autoload
(defun nix-log (file &optional attribute)
  "Show the build log of FILE, or of its ATTRIBUTE."
  (interactive (nix-tools--read-target))
  (nix-tools--run "nix log" (nix-tools--file-command "log" file attribute)))

;;;###autoload
(defun nix-search (query &optional flake)
  "Search the packages of FLAKE for QUERY, regexps separated by spaces.
A package matches when every regexp does.  FLAKE defaults to
`nix-search-flake'."
  (interactive (list (read-string "Search packages for: ")
                     (read-string "In flake: " nix-search-flake)))
  (let ((regexps (split-string query)))
    (unless regexps (user-error "Give a word to search for, or ^ for every package"))
    (nix-tools--run "nix search"
                    `(,nix-executable "search" "--" ,(or flake nix-search-flake) ,@regexps))))

;;; Going to a definition

(defvar-local nix-tools--stopped nil
  "Whether the run in this buffer was interrupted.")

(defun nix-tools--note-stop (process &rest _)
  "Note in its buffer that a Nix PROCESS is being interrupted.
Nix then exits as it does after an error, so its status cannot tell.
Return nil, for `interrupt-process-functions' to go on."
  (when-let* ((buffer (and (processp process) (process-buffer process)))
              ((buffer-live-p buffer))
              ((eq (buffer-local-value 'major-mode buffer) 'nix-compilation-mode)))
    (with-current-buffer buffer (setq nix-tools--stopped t)))
  nil)

(defun nix-tools--parse-edit (output)
  "The (FILE . LINE) in OUTPUT of nix edit under the editor \"echo emacs\".
LINE is 1 when Nix knows none.  Nil when OUTPUT names no file."
  (when (string-match "^emacs \\(?:\\+\\([0-9]+\\) \\)?\\(/.*?\\)\r?$" output)
    (cons (match-string 2 output)
          (string-to-number (or (match-string 1 output) "1")))))

(defun nix-tools--visit-from (origin file line)
  "Visit FILE at LINE if ORIGIN is still the selected buffer, else say where it is."
  (if (not (eq origin (window-buffer)))
      (message "Defined at %s:%d" file line)
    (find-file file)
    (goto-char (point-min))
    (forward-line (1- line))))

(defun nix-tools--edit-finish (origin buffer status)
  "Visit the definition nix edit wrote in BUFFER, asked for in ORIGIN.
STATUS is how the run ended: a failed one shows BUFFER.  An interrupted,
replaced or killed one does nothing."
  (when (and (not (buffer-local-value 'nix-tools--stopped buffer))
             (string-match-p "\\`\\(?:finished\\|exited\\)" status))
    (if-let* (((equal status "finished\n"))
              (place (nix-tools--parse-edit (with-current-buffer buffer (buffer-string)))))
        (nix-tools--visit-from origin (car place) (cdr place))
      (display-buffer buffer))))

;;;###autoload
(defun nix-edit (file attribute)
  "Visit the source that defines ATTRIBUTE of FILE.
Nix looks for it in the background; its output shows only when it fails."
  (interactive (nix-tools--read-target))
  (when (file-remote-p default-directory)
    (user-error "Cannot look for a definition on another machine"))
  (add-hook 'interrupt-process-functions #'nix-tools--note-stop)
  (let* ((origin (current-buffer))
         ;; Nix gives the line only to an editor it knows by name.
         (compilation-environment (cons "EDITOR=echo emacs" compilation-environment))
         (display-buffer-overriding-action '(display-buffer-no-window (allow-no-window . t)))
         (buffer (nix-tools--run "nix edit" (nix-tools--file-command "edit" file attribute))))
    (with-current-buffer buffer
      (add-hook 'compilation-finish-functions
                (apply-partially #'nix-tools--edit-finish origin) nil t))
    buffer))

;;; Flakes

(defun nix-flake--root ()
  "The directory of the flake `default-directory' is in."
  (expand-file-name
   (or (locate-dominating-file default-directory "flake.nix")
       (user-error "No flake.nix in %s or above it" (abbreviate-file-name default-directory)))))

(defun nix-flake--installable (attribute)
  "The installable for ATTRIBUTE, nil for the default, of the flake here.
As \".\" Nix takes only the files Git tracks, not the whole directory."
  (if attribute (concat ".#" attribute) "."))

(defvar nix-flake--impure)
(defvar nix-flake--no-update-lock-file)
(defvar nix-flake--print-build-logs)

(defun nix-flake--options ()
  "The Nix options the popup's switches turn on in this buffer."
  `(,@(and nix-flake--impure '("--impure"))
    ,@(and nix-flake--no-update-lock-file '("--no-update-lock-file"))
    ,@(and nix-flake--print-build-logs '("--print-build-logs"))))

(defun nix-flake--run (subcommand &rest arguments)
  "Run nix SUBCOMMAND, a list, with ARGUMENTS at the root of the flake."
  (let ((default-directory (nix-flake--root)))
    (nix-tools--run (string-join (cons "nix" subcommand) " ")
                    `(,nix-executable ,@subcommand ,@(nix-flake--options) ,@arguments))))

(defun nix-flake--read-attribute (verb)
  "Read the attribute of the flake to VERB; nil means the default one."
  (nix-tools--read-attribute (format "%s attribute (empty for the default): " verb)))

(defun nix-flake-build (&optional attribute)
  "Build the flake's ATTRIBUTE, or its default package."
  (interactive (list (nix-flake--read-attribute "Build")))
  (nix-flake--run '("build") (nix-flake--installable attribute)))

(defun nix-flake-run (&optional attribute)
  "Run the flake's ATTRIBUTE, or its default app, in a terminal."
  (interactive (list (nix-flake--read-attribute "Run")))
  (let ((default-directory (nix-flake--root)))
    (apply #'romacs-term-run-command "*nix run*" nix-executable "run"
           `(,@(nix-flake--options) ,(nix-flake--installable attribute)))))

(defun nix-flake-log (&optional attribute)
  "Show the build log of the flake's ATTRIBUTE, or of its default package."
  (interactive (list (nix-flake--read-attribute "Log of")))
  (nix-flake--run '("log") (nix-flake--installable attribute)))

(defun nix-flake-show ()
  "Show what the flake provides."
  (interactive)
  (nix-flake--run '("flake" "show") "."))

(defun nix-flake-check ()
  "Check that the flake evaluates and its checks build."
  (interactive)
  (nix-flake--run '("flake" "check") "."))

(defun nix-flake-lock ()
  "Lock the inputs the flake's lock file does not have yet."
  (interactive)
  (nix-flake--run '("flake" "lock") "."))

(defun nix-flake-update (&optional inputs)
  "Update INPUTS, a list of names, in the flake's lock file; nil is all."
  (interactive (list (split-string (read-string "Inputs to update (empty for all): "))))
  (when nix-flake--no-update-lock-file
    (user-error "Keep the lock file is on: turn it off to update"))
  (apply #'nix-flake--run '("flake" "update") "--" inputs))

(romacs-mode-menu-define-default nix-flake-map
  "Nix flake commands."
  :description (lambda () (format "Flake %s" (abbreviate-file-name (nix-flake--root))))
  :group "Outputs"
  "b" ("Build" nix-flake-build)
  "r" ("Run" nix-flake-run)
  "o" ("Build log" nix-flake-log)
  "s" ("Show" nix-flake-show)
  "c" ("Check" nix-flake-check)
  :group "Lock file"
  "l" ("Lock new inputs" nix-flake-lock)
  "u" ("Update" nix-flake-update)
  :group "Options"
  "i" ("Impure" :switch nix-flake--impure)
  "n" ("Keep the lock file" :switch nix-flake--no-update-lock-file)
  "L" ("Print build logs" :switch nix-flake--print-build-logs))

;;;###autoload
(defun nix-flake ()
  "Choose a command for the flake the current buffer is in."
  (interactive)
  (nix-flake--root)
  (keymap-popup nix-flake-map))

;;; REPL

(defvar nix-tools--repl nil
  "The terminal buffer of the REPL `nix-repl' started last, or nil.")

;;;###autoload
(defun nix-repl ()
  "Go to the Nix REPL, starting it when it is not running."
  (interactive)
  (if (and (buffer-live-p nix-tools--repl)
           (with-current-buffer nix-tools--repl (romacs-term-running-p)))
      (pop-to-buffer nix-tools--repl)
    (setq nix-tools--repl (romacs-term-run-command "*nix repl*" nix-executable "repl"))))

(provide 'nix-tools)
;;; nix-tools.el ends here
