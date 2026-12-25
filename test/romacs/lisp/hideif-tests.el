;;; hideif-tests.el --- Which macros Hide-Ifdef knows  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'hideif)

(ert-deftest hideif-cplusplus-is-defined-in-cxx-alone ()
  "The mode says it, for a header as for a source file."
  (with-temp-buffer
    (c++-mode)
    (should (hif-__cplusplus))
    (c-mode)
    (should-not (hif-__cplusplus))))

(provide 'hideif-tests)
;;; hideif-tests.el ends here
