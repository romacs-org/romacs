;;; romacs-agent-browser-reading-tests.el --- Reading text and element refs  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-browser-hint)
(require 'romacs-agent-browser-tests)

(defvar romacs-browser-adblock-lists)
(defvar romacs-browser-adblock--sent)

(defun romacs-agent-browser-tests--read-form (html)
  "Read HTML on CEF, collapsing whitespace between words."
  (romacs-agent-browser-tests--on-cef (list (cons "read.html" html))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open
                                                  "url" (funcall url "read.html") "include" "none"))
           (read (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot
                                                  "page" (gethash "page" open) "include" "text")))
      (string-join (split-string (gethash "text" read)) " "))))

(ert-deftest romacs-agent-browser-dashboard-shows-rendered-words-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<h1>Revenue</h1><noscript>Fallback</noscript>
<svg><text>Jan</text><text>Feb</text><foreignObject width=80 height=40><div>Sum</div></foreignObject></svg>
where <math><mi>x</mi></math> is sales
<div style='text-transform:capitalize'>hello world<h2>Filters</h2></div>
<select><option>Oldest</option></select><button>Export</button>
<details><summary><h2>Help</h2></summary>Closed</details>")
                 "# Revenue Jan Feb Sum where 𝑥 is sales Hello World ## Filters Oldest Export ## Help")))

(ert-deftest romacs-agent-browser-hidden-slot-hides-text-and-headings-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<h1>Shop</h1><x-panel id=panel>Loose<h2>Secret</h2><p>More</p></x-panel>
<div hidden=until-found>Later<h2>Hidden</h2></div><p>End</p>
<script>panel.attachShadow({mode:'open'}).innerHTML='<div hidden><slot></slot></div>'</script>")
                 "# Shop End")))

(ert-deftest romacs-agent-browser-two-code-views-share-a-box-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<h1>Config</h1><div><textarea readonly>server listen 8080\nroot one</textarea>
<textarea readonly>client connect 9090\nroot two</textarea>
<pre>server listen 8080</pre><pre>client connect 9090</pre></div><p>End</p>")
                 "# Config server listen 8080 root one client connect 9090 root two End")))

(ert-deftest romacs-agent-browser-form-field-names-cannot-redirect-the-walk-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<section><form id=f><h2>New node</h2><select name=childNodes><option>Page</option></select>
<button>Create</button></form></section><input form=f name=parentElement><p>Below</p>")
                 "## New node Page Create Below")))

(ert-deftest romacs-agent-browser-css-table-cells-stay-separate-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<style>.cell{display:table-cell}</style>
<div class=cell><h2>Delivery</h2>It arrived.</div><div class=cell>12:30</div>")
                 "## Delivery It arrived. 12:30")))

(ert-deftest romacs-agent-browser-offscreen-sections-preserve-repeated-title-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<h1>Manual</h1><div style='height:50000px'></div>
<section style='content-visibility:auto'><h2>Part</h2>Details of this part</section>
<p>Usage</p><h2>Usage</h2>First<h2>Usage</h2>Second Usage")
                 "# Manual Usage ## Usage First ## Usage Second Usage")))

(ert-deftest romacs-agent-browser-uppercase-expansion-before-title-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<div style='text-transform:uppercase'>Maße Straße Große Füße Maße<h2>Maße</h2>Ende</div>")
                 "MASSE STRASSE GROSSE FÜSSE MASSE ## MASSE ENDE")))

(ert-deftest romacs-agent-browser-greek-capitals-before-title-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<meta charset=utf-8><div lang=el style='text-transform:uppercase'>
12 Μαΐου 2026<h2>Νέα</h2>Νέα Νέα<h2>Νέα</h2>τέλος</div>")
                 "12 ΜΑΪΟΥ 2026 ## ΝΕΑ ΝΕΑ ΝΕΑ ## ΝΕΑ ΤΕΛΟΣ")))

(ert-deftest romacs-agent-browser-counts-visible-letters-before-title-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<meta charset=utf-8><svg width=90 height=20><text y=15>𝑥𝑥𝑥</text></svg>
<div style='visibility:hidden'>hidden words<h2>No</h2></div>
<x-panel id=panel>slotless words<h2>No</h2></x-panel>
😀<h2>Usage</h2>Usage notes
<script>panel.attachShadow({mode:'open'})</script>")
                 "𝑥𝑥𝑥 😀 ## Usage Usage notes")))

(ert-deftest romacs-agent-browser-nested-code-views-keep-both-sources-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  "<div><div><pre>alpha line one</pre><textarea readonly>alpha line one\nalpha two</textarea></div>
<pre>beta line one</pre><textarea readonly>beta line one\nbeta two</textarea></div><p>End</p>")
                 "alpha line one alpha two beta line one End beta line one beta two")))

(ert-deftest romacs-agent-browser-hidden-main-leaves-sign-in-visible-on-cef ()
  (should (equal (romacs-agent-browser-tests--read-form
                  (concat "<main hidden>" (make-string 210 ?x) "</main><h1>Sign in</h1>"))
                 "# Sign in")))

(ert-deftest romacs-agent-browser-sections-ignore-the-contents-list-on-cef ()
  (romacs-agent-browser-tests--on-cef
      '(("guide.html" . "<meta charset=utf-8><main lang=el>
<nav><p><a href=#u>Usage</a></p><p><a href=#f>Files</a></p></nav>
<nav><p><a href=#u>Usage</a></p><p><a href=#f>Files</a></p></nav>
<h2 id=u>Usage</h2><section><h3>Options</h3><div style='display:contents'>Run the command.</div>
<p style='text-transform:uppercase'>Γρήγορη εκκίνηση</p></section><h2 id=f>Files</h2><p>Paths</p></main>"))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "guide.html")))
           (page (gethash "page" open))
           (usage (lambda ()
                    (gethash "text" (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot
                                                                     "page" page "section" "Usage"))))
           (before (funcall usage)))
      (romacs-agent-browser-tests--value page "document.querySelector('main').append(...document.querySelectorAll('nav'))")
      (dolist (text (list before (funcall usage)))
        (should (equal (string-trim text) "## Usage\n### Options\nRun the command.\n\nΓΡΗΓΟΡΗ ΕΚΚΙΝΗΣΗ"))))))

(ert-deftest romacs-agent-browser-outline-skips-hidden-twins-on-cef ()
  (romacs-agent-browser-tests--on-cef
      '(("guide.html" . "<div><h1 hidden>Usage</h1><h2 style='display:inline'>Usage</h2> <a href=#e>edit</a></div>
<p>Run the command.</p>"))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "guide.html")))
           (page (gethash "page" open)))
      (should (equal (gethash "outline" open) "0 @0 ## Usage"))
      (should (equal (gethash "text" (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot
                                                                      "page" page "section" 0))
                     "## Usage\nedit\n\nRun the command.")))))

(ert-deftest romacs-agent-browser-code-viewer-expands-in-place-on-cef ()
  (romacs-agent-browser-tests--on-cef
      '(("example.html" . "<h2>Intro</h2><p>long code one</p><h2>Example</h2>
<div><div>long code one</div><textarea readonly>long code one\nmore lines</textarea></div>"))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "example.html")))
           (read (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot
                                                   "page" (gethash "page" open) "include" "text")))
      (should (equal (gethash "text" read) "## Intro\n\nlong code one\n\n## Example\nlong code one\nmore lines")))))

(defun romacs-agent-browser-tests--page-cpu (page)
  "Seconds spent on PAGE's renderer thread."
  (let ((metrics (plist-get (romacs-browser-call page "Performance.getMetrics") :metrics)))
    (plist-get (seq-find (lambda (m) (equal (plist-get m :name) "TaskDuration")) metrics) :value)))

(ert-deftest romacs-agent-browser-repeated-headings-scale-on-cef ()
  "Four times as many replies must not cost sixteen times as much to locate."
  (romacs-agent-browser-tests--on-cef
      '(("chat.html" . "<meta charset=utf-8><body><main style=text-transform:uppercase></main><script>
function replies(n) {
  document.querySelector('main').innerHTML = Array.from({length:n}, (_,i) =>
    '<h2>Reply</h2>Die Straße '+i+' ist lang.').join('');
  return document.body.innerText.length;
}</script>"))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "chat.html")
                                                  "include" "none"))
           (page (gethash "page" open)))
      (romacs-browser-call page "Performance.enable" '(:timeDomain "threadTicks"))
      (cl-flet ((cost (n)
                  (romacs-agent-browser-tests--value page (format "replies(%d)" n))
                  (let* ((start (romacs-agent-browser-tests--page-cpu page))
                         (read (romacs-browser-read page '(:include "text" :offset 0 :textLimit 100)))
                         (elapsed (- (romacs-agent-browser-tests--page-cpu page) start)))
                    (should (string-prefix-p "## REPLY" (plist-get read :text)))
                    elapsed)))
        (let ((small (cost 300)))
          (should (< (cost 1200) (+ 0.1 (* 8 small)))))))))

(ert-deftest romacs-agent-browser-sections-outlive-the-outline-budget-on-cef ()
  (romacs-agent-browser-tests--on-cef
      '(("book.html" . "<body><script>
for (let i = 0; i < 405; i++) {
  const title = i < 399 ? 'A sufficiently long heading to fill up the outline ' : 'Part ';
  document.write('<h2>' + title + i + '</h2><p>Body ' + i + '</p>');
}
</script>"))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "book.html")
                                                   "include" "outline"))
           (section (lambda (key)
                      (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot
                                                        "page" (gethash "page" open) "section" key)))
           (late (funcall section "Part 403"))
           (edge (funcall section "399")))
      (should (equal (gethash "section" late) "## Part 403"))
      (should (equal (string-trim (gethash "text" edge)) "## Part 399\n\nBody 399"))
      (should (string-suffix-p " more)" (gethash "outline" open))))))

(ert-deftest romacs-agent-browser-pages-through-emoji-on-cef ()
  (romacs-agent-browser-tests--on-cef
      `(("text.html" . ,(concat "<meta charset=utf-8><button aria-label='" (make-string 78 ?x) "😀 end'>😀α😀</button>")))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "text.html")))
           (read (lambda (offset)
                   (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot "page" (gethash "page" open)
                                                     "include" "text" "limit" 1 "offset" offset)))
           (offset 0) pieces)
      (while (numberp offset)
        (let ((part (funcall read offset)))
          (push (gethash "text" part) pieces)
          (setq offset (gethash "next" part))
          (should (or (eq offset :null) (< (gethash "offset" part) offset)))))
      (should (equal (apply #'concat (nreverse pieces)) "😀α😀"))
      (should (equal (gethash "text" (funcall read 1)) "α"))
      (let ((elements (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot
                                                        "page" (gethash "page" open) "include" "elements")))
        (should (string-suffix-p "😀…" (gethash "elements" elements)))))))

(ert-deftest romacs-agent-browser-plaintext-editor-on-cef ()
  (romacs-agent-browser-tests--on-cef
      '(("edit.html" . "<div contenteditable=plaintext-only aria-label=Draft>Old</div>"))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "edit.html")
                                                   "include" "elements"))
           (page (gethash "page" open))
           (ref (romacs-agent-browser-tests--ref (gethash "elements" open) "textbox Draft")))
      (should (natnump ref))
      (dolist (group '(inputs all))
        (should (equal (plist-get (car (romacs-browser-elements page group)) :name) "Draft")))
      (romacs-agent-browser-tests--call #'romacs-agent-browser--act "page" page "action" "type" "ref" ref "text" "νέο 😀")
      (should (equal (romacs-agent-browser-tests--value page "document.body.innerText") "νέο 😀")))))

(defun romacs-agent-browser-tests--redraw-long-labels (page lines)
  "Replacing a button or row on PAGE beyond the clip in LINES invalidates its ref."
  (let ((approve (romacs-agent-browser-tests--ref lines "button Approve"))
        (cancel (romacs-agent-browser-tests--ref lines "button Cancel (Order")))
    (should (and approve cancel))
    (romacs-agent-browser-tests--value
     page "for (const el of document.querySelectorAll('dialog, li')) el.innerHTML = el.innerHTML.replace('231', '232')")
    (should (equal (list (romacs-browser-read-act page approve 'click) (romacs-browser-read-act page cancel 'click))
                   '((:gone t) (:gone t))))))

(ert-deftest romacs-agent-browser-redraw-in-a-renamed-dialog-on-cef ()
  (romacs-agent-browser-tests--on-cef
      '(("order.html" . "<dialog open id=d aria-label='Delete the archived customer order and every attachment number 231'>
<button>Confirm</button></dialog>"))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "order.html")
                                                  "include" "elements"))
           (page (gethash "page" open))
           (ref (romacs-agent-browser-tests--ref (gethash "elements" open) "button Confirm")))
      (should (natnump ref))
      (romacs-agent-browser-tests--value page "d.ariaLabel=d.ariaLabel.replace('231','777'); d.innerHTML=d.innerHTML")
      (should (plist-get (romacs-browser-read-act page ref 'click) :gone)))))

(ert-deftest romacs-agent-browser-a-gone-ref-finds-only-its-own-link-on-cef ()
  "A ref whose element is gone acts on nothing, but a link the page drew
again, the only one of its name and URL, on the page it was read on."
  (romacs-agent-browser-tests--on-cef
      `(("docs.html" . "<!doctype html><title>Docs</title><p>docs</p>")
        ("rows.html" . ,(concat "<!doctype html><title>Rows</title><main>"
                                "<div id=r1>one <button onclick=\"document.title = 'deleted 1'\">Delete</button></div>"
                                "<div id=r2>two <button onclick=\"document.title = 'deleted 2'\">Delete</button></div>"
                                "<p id=save><button onclick=\"document.title = 'saved'\">Save</button></p>"
                                "<p id=act><a href=\"#\" onclick=\"document.title = 'removed'\">Remove</a></p>"
                                "<p id=docs><a href=\"docs.html\">Docs</a></p>"
                                "<dialog open><button>Approve " (make-string 80 ?x) " 231</button></dialog>"
                                "<ul><li>Order " (make-string 60 ?x) " 231 <button>Cancel</button></li>"
                                "<li>Other <button>Cancel</button></li></ul></main>")))
    (let* ((page (gethash "page" (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "rows.html"))))
           (act (lambda (&rest pairs) (apply #'romacs-agent-browser-tests--call #'romacs-agent-browser--act "page" page pairs)))
           (lines (lambda () (gethash "elements" (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot
                                                                                 "page" page "include" "elements"))))
           (deletes (lambda (text) (mapcar #'string-to-number (seq-filter (lambda (line) (string-match-p "button Delete\\(?: (\\|$\\)" line))
                                                                           (split-string text "\n")))))
           (initial (funcall lines))
           (first-delete (car (funcall deletes initial)))
           (save (romacs-agent-browser-tests--ref initial "button Save"))
           (remove (romacs-agent-browser-tests--ref initial "link Remove"))
           (docs (romacs-agent-browser-tests--ref initial "link Docs")))
      (romacs-agent-browser-tests--redraw-long-labels page initial)
      (should (natnump first-delete))
      (ert-info ("Of two buttons alike, the one gone is gone: its twin is not clicked")
        (romacs-agent-browser-tests--value page "document.getElementById('r1').remove()")
        (should-error (funcall act "action" "click" "ref" first-delete) :type 'user-error)
        (should (equal (romacs-agent-browser-tests--value page "document.title") "Rows")))
      (ert-info ("A button drawn again, the only one of its name, is gone too")
        (romacs-agent-browser-tests--value page "(() => { const p = document.getElementById('save'); \
p.innerHTML = p.innerHTML; return true; })()")
        (should-error (funcall act "action" "click" "ref" save) :type 'user-error)
        (should (equal (romacs-agent-browser-tests--value page "document.title") "Rows")))
      (ert-info ("A link that acts on its own page, drawn again, is gone too")
        (romacs-agent-browser-tests--value page "(() => { const p = document.getElementById('act'); \
p.innerHTML = p.innerHTML; return true; })()")
        (should-error (funcall act "action" "click" "ref" remove) :type 'user-error)
        (should (equal (romacs-agent-browser-tests--value page "document.title") "Rows")))
      (ert-info ("A unique link drawn again is found again")
        (romacs-agent-browser-tests--value page "(() => { const p = document.getElementById('docs'); \
p.innerHTML = p.innerHTML; return true; })()")
        (should (equal (gethash "title" (funcall act "action" "click" "ref" docs)) "Docs")))
      (romacs-agent-browser-tests--call #'romacs-agent-browser--navigate "page" page "go" "back")
      (let ((docs (romacs-agent-browser-tests--ref (funcall lines) "link Docs"))
            (delete (car (funcall deletes (funcall lines)))))
        (should (natnump delete))
        (ert-info ("A page a router drew anew has none of the refs before")
          (romacs-agent-browser-tests--value page "(() => { history.pushState({}, '', 'rows.html?other'); \
document.querySelector('main').innerHTML = '<button onclick=\"document.title = \\'wrong\\'\">Delete</button> \
<a href=\"docs.html\">Docs</a>'; return true; })()")
          (should-error (funcall act "action" "click" "ref" delete) :type 'user-error)
          (should-error (funcall act "action" "click" "ref" docs) :type 'user-error)
          (should (equal (romacs-agent-browser-tests--value page "document.title") "Rows")))))))

(provide 'romacs-agent-browser-reading-tests)
;;; romacs-agent-browser-reading-tests.el ends here
