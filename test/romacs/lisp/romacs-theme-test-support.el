;;; romacs-theme-test-support.el --- What tests over every theme share  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(defun romacs-theme-test-danger-least (theme)
  "The contrast what destroys must have in THEME: 4.5:1, but where that
leaves its red nearly white, in the few themes of pale rows."
  (if (memq theme '(ephemeral fairy-floss nova zenburn)) 3.5 4.5))

(provide 'romacs-theme-test-support)
;;; romacs-theme-test-support.el ends here
