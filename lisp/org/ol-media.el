;;; ol-media.el --- Audio and video links in Org  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ol)

(declare-function romacs-media-play "romacs-media" (source))

(defun org-link--open-media (path _arg)
  "Play a local file or HTTP(S) URL from the media link at PATH."
  (romacs-media-play path))

(org-link-set-parameters "media" :follow #'org-link--open-media)

(provide 'ol-media)
;;; ol-media.el ends here
