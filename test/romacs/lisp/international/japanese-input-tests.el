;;; japanese-input-tests.el --- Typing with the japanese input method -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Keys go through the command loop and the input method, as typed ones do.

;;; Code:

(require 'ert)

(defun japanese-input-tests--type (keys)
  "Return the text typing KEYS with the `japanese' input method leaves."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (set-input-method "japanese")
      (execute-kbd-macro (vconcat keys))
      (buffer-string))))

(ert-deftest japanese-input-space-accepts-the-kana ()
  "SPC accepts the kana typed so far, a final n as ん, and inserts no space."
  (should (equal (japanese-input-tests--type "nihon ") "にほん"))
  (should (equal (japanese-input-tests--type "nihongo desu ") "にほんごです")))

(ert-deftest japanese-input-space-accepts-toggled-katakana ()
  "K still turns the pending kana to katakana, which SPC accepts."
  (should (equal (japanese-input-tests--type "kaK ") "カ")))

(ert-deftest japanese-input-toggled-katakana-ends-in-n ()
  "K turns a final n to ん as it turns the kana, whichever key accepts it."
  (should (equal (japanese-input-tests--type "panK ") "パン"))
  (should (equal (japanese-input-tests--type "ra-menK\r") "ラーメン"))
  (should (equal (japanese-input-tests--type "nihonKK ") "にほん")))

(ert-deftest japanese-input-space-alone-is-a-space ()
  "With no kana pending SPC inserts itself."
  (should (equal (japanese-input-tests--type " ") " "))
  (should (equal (japanese-input-tests--type "ka  ") "か ")))

(provide 'japanese-input-tests)
;;; japanese-input-tests.el ends here
