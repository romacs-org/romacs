;;; xdg-base-directories-tests.el --- Only absolute XDG paths count  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'xdg)

(ert-deftest xdg-base-directories-tests-absolute-only ()
  "A path that does not start at the root counts as unset, one in \"~\" too."
  (cl-flet ((read-as (value)
              (with-environment-variables
                  (("HOME" "/h") ("XDG_STATE_HOME" value) ("XDG_RUNTIME_DIR" value)
                   ("XDG_DATA_DIRS" value) ("XDG_CONFIG_DIRS" value))
                (list (xdg-state-home) (xdg-runtime-dir) (xdg-data-dirs) (xdg-config-dirs)))))
    (dolist (unset '(nil "" "state" "~/state" "$HOME/state"))
      (ert-info ((format "%S" unset))
        (should (equal (read-as unset)
                       '("/h/.local/state" nil ("/usr/local/share/" "/usr/share/") ("/etc/xdg"))))))
    (should (equal (read-as "/s") '("/s" "/s" ("/s/") ("/s/"))))
    (with-environment-variables (("XDG_DATA_DIRS" "/a:rel::~/b:/c/"))
      (should (equal (xdg-data-dirs) '("/a/" "/c/"))))))

(provide 'xdg-base-directories-tests)
;;; xdg-base-directories-tests.el ends here
