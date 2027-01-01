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
  (documents-tests--write file (documents-tests--objects dense) ""))

(defun documents-tests--encrypted (file &optional replacement)
  "Write five blank pages to FILE with password old, or new for REPLACEMENT."
  ;; IDs and encryption dictionaries from mutool clean -E aes-128 -O owner
  ;; -U old (or new). No external tool or encrypted streams needed at runtime.
  (documents-tests--write
   file (append '("<< /Type /Catalog /Version /1.6 /Pages 2 0 R >>"
                  "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R 7 0 R] /Count 5 >>")
                (make-list 5 "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Resources <<>> >>"))
   (apply #'format
          (concat "/ID[<%s><%s>]/Encrypt<</Filter/Standard/R 4/V 4/Length 128/P -4"
                  "/StmF/StdCF/StrF/StdCF/CF<</StdCF<</CFM/AESV2/Length 16>>>>/O<%s>/U<%s>>>")
          (if replacement
              '("2DD4B8AB5996C928B8F9941A3083E3B0" "2A6EF21B6216F87D73DED3D69ED64816"
                "10B591051F081398DCB19F7D256BD6BD2E1BD702C69E6511FEB6CB17B2D031EB"
                "5E395DE1691883CF74983CD06601B79728BF4E5E4E758A4164004E56FFFA0108")
            '("81D4693615F46A733621E52423695D4E" "FEDC7394F19F41BBFCC5BF041A84DDC3"
              "11BC82051F081398DCB19F7D256BD6BD2E1BD702C69E6511FEB6CB17B2D031EB"
              "92D2C86D17D61E81E9E8DA752C35A6AA28BF4E5E4E758A4164004E56FFFA0108")))))

(defun documents-tests--write (file objects trailer)
  "Write OBJECTS and extra TRAILER entries to PDF FILE."
  (let ((offsets nil) (coding-system-for-write 'binary))
    (with-temp-file file
      (set-buffer-multibyte nil)
      (insert "%PDF-1.4\n")
      (cl-loop for object in objects for n from 1
               do (push (1- (point)) offsets)
               (insert (format "%d 0 obj\n%s\nendobj\n" n object)))
      (let ((xref (1- (point))))
        (insert (format "xref\n0 %d\n0000000000 65535 f \n" (1+ (length offsets))))
        (dolist (offset (reverse offsets)) (insert (format "%010d 00000 n \n" offset)))
        (insert (format "trailer\n<< /Size %d /Root 1 0 R %s>>\nstartxref\n%d\n%%%%EOF\n" (1+ (length offsets)) trailer xref))))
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
