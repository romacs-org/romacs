;;; romacs-ui-showcase.el --- Every romacs-ui component in one buffer  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-ui-showcase' opens *Romacs UI Showcase*: the in-buffer UI kit
;; (lisp/ui/romacs-ui.el) and its light (lisp/ui/romacs-glow.el)
;; laid out together in foldable sections, so one look across themes
;; judges the whole visual language: the animated mark, rules in every
;; style, pills, chips, the hue wheel, a key-value block, cards,
;; beacons and a flash.

;;; Code:

(require 'romacs-ui-card)
(require 'romacs-glow)
(require 'romacs-sections)
(require 'romacs-key-hint)

(defconst romacs-ui-showcase-buffer "*Romacs UI Showcase*"
  "The showcase's buffer name.")

(defun romacs-ui-showcase--muted (text)
  "TEXT in the kit's muted label face."
  (propertize text 'face 'romacs-ui-rule-label))

(defun romacs-ui-showcase--hints ()
  "The showcase's commands as a live key-hint line."
  (romacs-key-hints '((romacs-ui-showcase-flash . "flash line")
                      (romacs-sections-toggle . "fold")
                      (revert-buffer . "refresh"))
                    'romacs-ui-rule-label))

(defun romacs-ui-showcase--header ()
  "Insert the header: the mark, the title and hints."
  (insert "  " (romacs-ui-mark) "  " (propertize "Romacs UI Kit" 'face 'romacs-ui-section-heading) "  "
          (romacs-ui-pill "GPU motion" :tone 'accent) " " (romacs-ui-chip "every theme" :tone 'muted) "\n"
          "      " (romacs-ui-showcase--muted "Rules, pills, chips, cards and marks: one face language.") "\n"
          "  " (romacs-ui-showcase--hints) "\n"
          (romacs-ui-rule :style 'accent) "\n\n"))

(defun romacs-ui-showcase--beacons ()
  "Insert the Motion section's body, a line of status beacons, one per state: the live ones pulse,
the settled ones are still dots."
  (insert "    ")
  (pcase-dolist (`(,label ,face ,still) '(("Running" romacs-ui-beacon) ("Waiting" romacs-ui-warning)
                                           ("Failed" romacs-ui-error t) ("Idle" romacs-ui-muted t)))
    (insert (propertize "●" 'face face 'romacs-block (unless still `(romacs-block :face ,face :motion romacs-ui-beacon)))
            " " label "    "))
  (insert "\n"))

(defun romacs-ui-showcase--rules ()
  "Insert the Rules section's body: every style, labelled, then an inset one."
  (pcase-dolist (`(,style . ,meta) '((hairline . "1px") (accent . "accent") (double . "2 × 1px") (dashed . "dashes")))
    (insert (romacs-ui-rule :label (capitalize (symbol-name style)) :meta meta :style style) "\n"))
  (insert "    " (romacs-ui-rule :label "Inset" :meta "40 columns" :width 40) "\n"))

(defun romacs-ui-showcase--badges ()
  "Insert the Pills and chips section's body, the hue wheel and an overflow."
  (let ((icons '((accent . branch) (info . note) (success . check)
                 (warning . warning) (error . error) (muted . tag))))
    (insert "    " (mapconcat (lambda (tone) (romacs-ui-pill (symbol-name tone) :tone tone
                                                           :icon (alist-get tone icons)))
                              romacs-ui-tones " ")
            "\n    " (mapconcat (lambda (tone) (romacs-ui-chip (symbol-name tone) :tone tone))
                                  romacs-ui-tones " ")
            "\n\n    " (mapconcat (lambda (i) (propertize (format "● hue %d" i) 'face (aref romacs-ui-hue-faces i)))
                                  (number-sequence 0 (1- (length romacs-ui-hue-faces))) "  ")
            "\n\n    " (romacs-ui-showcase--muted "Fitted to 36 columns  ")
            (romacs-ui-fit-chips (mapcar (lambda (ref) (concat (romacs-ui-chip ref :tone 'accent :icon 'branch) " "))
                                         '("main" "beta" "feat/ui-kit" "v0.1.1" "origin/main" "review"))
                                 36)
            "\n")))

(defun romacs-ui-showcase--kv ()
  "Insert the Key-value section's body: a VC-style header block."
  (insert (mapconcat
           (lambda (line) (concat "    " line "\n"))
           (split-string
            (romacs-ui-kv-block
            (list (cons "Head" (concat (romacs-ui-pill "feat/ui-kit" :tone 'accent :icon 'branch)
                                       "  Shared romacs-ui kit"))
                  (cons "Upstream" (concat (romacs-ui-pill "origin/beta" :tone 'info) "  "
                                           (romacs-ui-showcase--muted "↑2 ↓0")))
                  (cons "Tag" (romacs-ui-pill "v0.1.1" :tone 'muted :icon 'tag))
                  (cons "Review" (romacs-ui-pill "approved" :tone 'success :icon 'check))))
            "\n" t)
           "")))

(defun romacs-ui-showcase--cards ()
  "Insert the Cards section's body: a bubble, tones, senders, one inside another."
  (insert (romacs-ui-bubble "A bubble is as wide as its words." :look 'accent) "\n")
  (pcase-dolist (`(,look ,icon ,title ,text) '((info note "Info" "One box behind the text, drawn by the GPU, however long it is.")
                                               (success check "Success" "Copying a card copies its words.")
                                               (warning warning "Warning" "Every colour here is derived from the theme.")
                                               (error error "Error" "A failed read says what failed, in Lisp terms.")))
    (insert (romacs-ui-card text :look look :head (romacs-ui-card-head title :look look :icon icon)) "\n"))
  (insert (romacs-ui-card "The full log is one key away."
                          :look 'romacs-ui-hue-5
                          :head (romacs-ui-card-head "Mail lane" :look 'romacs-ui-hue-5 :icon "←"
                                                     :state "completed" :state-tone 'success :meta "17:32")
                          :footer "A sender keeps its hue")
          "\n" (romacs-ui-card "What goes out is an outline." :outline t :head (romacs-ui-card-head "Sent"))
          "\n" (romacs-ui-card (concat "One card holds another.\n\n" (romacs-ui-card "(car card)" :outline t) "\n") :look 'note)))

(defconst romacs-ui-showcase--sections
  '(("Motion" vc-agent romacs-ui-showcase--beacons "beacon · flash")
    ("Rules" narrow romacs-ui-showcase--rules "5 styles")
    ("Pills and chips" tag romacs-ui-showcase--badges "6 tones · 8 hues")
    ("Key-value" commit romacs-ui-showcase--kv nil)
    ("Cards" note romacs-ui-showcase--cards "tones · senders · nesting"))
  "The showcase's sections: (TITLE ICON BODY-FUNCTION META).")

(defun romacs-ui-showcase--heading (section)
  "SECTION's heading, an entry of `romacs-ui-showcase--sections', as a
function of whether it is open."
  (pcase-let ((`(,title ,icon ,_ ,meta) section))
    (lambda (open) (romacs-ui-section-heading title :icon icon :open open :meta meta :rule t))))

(defun romacs-ui-showcase--render ()
  "Draw the whole showcase in the current buffer."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (romacs-sections-reset)
    (insert "\n")
    (romacs-ui-showcase--header)
    (dolist (section romacs-ui-showcase--sections)
      (romacs-sections-insert (romacs-ui-showcase--heading section)
                              :body (lambda () (funcall (nth 2 section)) (insert "\n"))))
    (goto-char (point-min))))

;;;; Commands

(defun romacs-ui-showcase-flash ()
  "Wash the line at point once (`romacs-ui-glow')."
  (interactive nil romacs-ui-showcase-mode)
  (romacs-ui-glow (line-beginning-position) (line-end-position) 'romacs-flash))

(defvar-keymap romacs-ui-showcase-mode-map
  :doc "Keys of `romacs-ui-showcase-mode'."
  :parent romacs-sections-mode-map
  "f" #'romacs-ui-showcase-flash)

(define-derived-mode romacs-ui-showcase-mode romacs-sections-mode "UI Showcase"
  "Every component of the romacs-ui kit, live, in foldable sections.
\\{romacs-ui-showcase-mode-map}"
  :interactive nil
  (setq-local revert-buffer-function (lambda (&rest _) (romacs-ui-showcase--render))
              truncate-lines t))

;;;###autoload
(defun romacs-ui-showcase ()
  "Open *Romacs UI Showcase*: every romacs-ui component and motion at once."
  (interactive)
  (let ((buffer (get-buffer-create romacs-ui-showcase-buffer)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'romacs-ui-showcase-mode) (romacs-ui-showcase-mode))
      (romacs-ui-showcase--render))
    (pop-to-buffer-same-window buffer)
    buffer))

(provide 'romacs-ui-showcase)
;;; romacs-ui-showcase.el ends here
