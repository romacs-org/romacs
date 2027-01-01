;;; documents-test-fixture.el --- Three-page PDF fixture  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'documents)

;;;; A PDF of our own

(defun documents-tests--objects (&optional dense)
  "The objects of a PDF of three pages, each saying which, with an outline.
With DENSE, repeat the word page 100 times on the first page."
  (let ((page (lambda (text &optional more size)
                (let ((content (format "BT /F1 %d Tf 72 700 Td (%s) Tj %sET" (or size 24) text
                                       (if more (format "0 -30 Td (%s) Tj " more) ""))))
                  (format "<< /Length %d >>\nstream\n%s\nendstream" (length content) content)))))
    (list "<< /Type /Catalog /Pages 2 0 R /Outlines 9 0 R /PageLabels << /Nums [0 << /S /r >> 1 << /S /D /St 1 >>] >> >>"
          "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>"
          "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Contents 6 0 R /Resources << /Font << /F1 11 0 R >> >> /Annots [<< /Type /Annot /Subtype /Link /Rect [72 690 300 730] /Dest [5 0 R /Fit] >>] >>"
          "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Contents 7 0 R /Resources << /Font << /F1 11 0 R >> >> >>"
          "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Contents 8 0 R /Resources << /Font << /F1 11 0 R >> >> >>"
          (if dense
              (funcall page (apply #'concat (make-list 100 "page ")) nil 1)
            (funcall page "First page"))
          (funcall page "Second kidney page" "renal artery here") (funcall page "Third page")
          "<< /Type /Outlines /First 10 0 R /Last 10 0 R /Count 1 >>"
          "<< /Title (Renal) /Parent 9 0 R /Dest [4 0 R /Fit] >>"
          "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")))

(defun documents-tests--pdf (file &optional dense)
  "Write FILE with the three pages from `documents-tests--objects' for DENSE."
  (let ((offsets nil) (coding-system-for-write 'binary))
    (with-temp-file file
      (set-buffer-multibyte nil)
      (insert "%PDF-1.4\n")
      (cl-loop for object in (documents-tests--objects dense) for n from 1
               do (push (1- (point)) offsets)
               (insert (format "%d 0 obj\n%s\nendobj\n" n object)))
      (let ((xref (1- (point))))
        (insert (format "xref\n0 %d\n0000000000 65535 f \n" (1+ (length offsets))))
        (dolist (offset (reverse offsets)) (insert (format "%010d 00000 n \n" offset)))
        (insert (format "trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" (1+ (length offsets)) xref))))
    file))

(defmacro documents-tests--with-pdf (file &rest body)
  "Evaluate BODY with FILE the name of a PDF of three pages."
  (declare (indent 1))
  `(let* ((directory (make-temp-file "documents-tests-" t))
          (,file (expand-file-name "book.pdf" directory))
          (documents-database (expand-file-name "documents.sqlite" directory)))
     (documents-tests--pdf ,file)
     (unwind-protect (progn ,@body)
       (delete-directory directory t))))

(provide 'documents-test-fixture)
;;; documents-test-fixture.el ends here
