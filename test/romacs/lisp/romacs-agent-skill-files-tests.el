;;; romacs-agent-skill-files-tests.el --- Local skill discovery  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'romacs-agent-skill-files)

(defun romacs-agent-skill-files-tests--write (root folder text)
  (let ((directory (expand-file-name folder root)))
    (make-directory directory t)
    (with-temp-file (expand-file-name "SKILL.md" directory)
      (insert text))))

(ert-deftest romacs-agent-skill-files-ordered-roots ()
  (ert-with-temp-directory root :suffix "-skills"
    (let ((other (expand-file-name "other" root)))
      (romacs-agent-skill-files-tests--write
       root "alias" "---\nname: 'build'\ndescription: \"Build: α\"\n---\nhidden: true")
      (romacs-agent-skill-files-tests--write root "plain" "name: ignored")
      (romacs-agent-skill-files-tests--write other "build" "shadowed")
      (romacs-agent-skill-files-tests--write
       other "third" "---\ndescription: >-\n  Two lines\n  folded.\ntags: []\n---")
      (should (equal (romacs-agent-skill-files
                      (list (expand-file-name "missing" root) root other))
                     '(:skills (("build" . "Build: α") ("plain" . "")
                                ("third" . "Two lines folded."))))))))

(ert-deftest romacs-agent-skill-files-visibility ()
  (ert-with-temp-directory root :suffix "-skills"
    (dolist (flag '("user-invocable: false # private" "hidden: true"
                    "disabled: true" "enabled: false"))
      (romacs-agent-skill-files-tests--write
       root (car (split-string flag ":")) (concat "---\n" flag "\n---\n")))
    (romacs-agent-skill-files-tests--write root ".hidden" "private")
    (romacs-agent-skill-files-tests--write root "bad" "---\nname: bad/name\n---")
    (make-directory (expand-file-name "directory/SKILL.md" root) t)
    (romacs-agent-skill-files-tests--write
     root "public" "---\r\ndescription: |\r\n  One\r\n  two\r\nhidden: false\r\n---\r\n")
    (should (equal (romacs-agent-skill-files (list root))
                   '(:skills (("public" . "One two")))))))

(ert-deftest romacs-agent-skill-files-bounded-header ()
  (ert-with-temp-directory root :suffix "-skills"
    (let ((large (make-string 70000 ?x)))
      (romacs-agent-skill-files-tests--write
       root "long" (concat "---\ndescription: " large "\n---\n"))
      (romacs-agent-skill-files-tests--write root "broken" "---\nname: broken")
      (romacs-agent-skill-files-tests--write
       root "short" (concat "---\nname: ok\n---\n" large))
      (should (equal (romacs-agent-skill-files (list root))
                     '(:skills (("ok" . ""))))))))

(provide 'romacs-agent-skill-files-tests)
;;; romacs-agent-skill-files-tests.el ends here
