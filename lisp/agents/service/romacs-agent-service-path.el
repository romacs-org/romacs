;;; romacs-agent-service-path.el --- Private directories for agent transports  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'romacs-agent-core)
(require 'romacs-service-socket)

(defun romacs-agent-service-directory (name)
  "Return the socket directory for transport NAME.
Without XDG_RUNTIME_DIR, check every directory below the system
temporary directory.  Resolve only that directory's own alias for
the checks, retaining the short /tmp address on macOS."
  (let ((root (romacs-agent--runtime-root)))
    (unless (getenv "XDG_RUNTIME_DIR")
      (let ((dir (file-truename (expand-file-name "../../.." root))))
        (dolist (part (list (format "romacs%d" (user-uid)) "romacs" "agents" name))
          (setq dir (romacs-service-ensure-private-dir (expand-file-name part dir))))))
    (expand-file-name name root)))

(provide 'romacs-agent-service-path)
;;; romacs-agent-service-path.el ends here
