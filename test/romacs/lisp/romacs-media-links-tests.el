;;; romacs-media-links-tests.el --- Explicit playback in other modes -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'shr)
(require 'org)
(require 'mailcap)
(require 'romacs-mail-show)

(ert-deftest romacs-media-links-shr-preserves-browsing ()
  (let (played)
    (cl-letf (((symbol-function 'romacs-media-play) (lambda (url) (push url played))))
      (dolist (dom '((audio ((src . "/clip.ogg")))
                     (video nil (source ((src . "/clip.ogg"))))))
        (with-temp-buffer
          (shr-insert-document `(body nil (base ((href . "https://example.org/page"))) ,dom))
          (goto-char (point-min))
          (search-forward "[")
          (should-not played)
          (should (eq (key-binding (kbd "RET")) 'shr-browse-url))
          (call-interactively (key-binding (kbd "M-p")))
          (should (equal (pop played) "https://example.org/clip.ogg")))))))

(ert-deftest romacs-media-links-org-follows-only-on-request ()
  (with-temp-buffer
    (let (played)
      (cl-letf (((symbol-function 'romacs-media-play) (lambda (url) (push url played))))
        (insert "[[media:https://example.org/movie][Movie]]")
        (org-mode)
        (goto-char (point-min))
        (should-not played)
        (org-open-at-point)
        (should (equal played '("https://example.org/movie")))))))

(ert-deftest romacs-media-links-mail-explicit-play ()
  (with-temp-buffer
    (insert (propertize "clip" 'romacs-mail-attachment
                        `(:message ,(romacs-agent-rpc-object "mail" "clip@example.org") :part 2)))
    (goto-char (point-min))
    (setq-local romacs-mail-point-function (lambda () '("clip@example.org" nil "Clip")))
    (let (callback played)
      (cl-letf (((symbol-function 'romacs-media-play) (lambda (file) (setq played file)))
                ((symbol-function 'romacs-mail-request)
                 (lambda (method params fn)
                   (should (equal method "part"))
                   (should (equal (gethash "message" params) "clip@example.org"))
                   (setq callback fn))))
        (romacs-mail-show-open-or-toggle t)
        (should-not played)
        (funcall callback (romacs-agent-rpc-object "path" "/tmp/part-2") nil)
        (should (equal played "/tmp/part-2"))))))

(ert-deftest romacs-media-links-mailcap-user-viewer ()
  (let ((mailcap-user-mime-data '(((type . "video/.*") (viewer . "my-player %s")))))
    (should (equal (mailcap-mime-info "video/mpeg") "my-player %s"))))

;;; romacs-media-links-tests.el ends here
