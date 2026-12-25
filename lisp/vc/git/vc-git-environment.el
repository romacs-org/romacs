;;; vc-git-environment.el --- What turns git to another repository  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The one list of these variables, for the version control views and for
;; the agents: each runs git in a directory and means that directory's
;; repository.

;;; Code:

(defconst vc-git-redirecting-variables
  '("GIT_DIR" "GIT_COMMON_DIR" "GIT_WORK_TREE" "GIT_INDEX_FILE" "GIT_OBJECT_DIRECTORY"
    "GIT_ALTERNATE_OBJECT_DIRECTORIES" "GIT_NAMESPACE")
  "Variables that turn git from the repository it runs in to another one.
A Romacs started by a git hook inherits them.  As entries of
`process-environment', names alone, they unset themselves.")

(defconst vc-git-environment-unset
  (concat "unset " (mapconcat #'identity vc-git-redirecting-variables " "))
  "The shell command that unsets `vc-git-redirecting-variables'.")

(provide 'vc-git-environment)
;;; vc-git-environment.el ends here
