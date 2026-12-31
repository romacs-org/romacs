;;; romacs-agent-browser-act-tests.el --- Acting on fields in CEF  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-browser-downloads)
(require 'romacs-agent-browser-tests)

(defvar romacs-browser-adblock-lists)
(defvar romacs-browser-adblock--sent)
(declare-function romacs-browser--focus "prims/browser.rs" (id flag))

(defmacro romacs-agent-browser-tests--on-form (html &rest body)
  "Open HTML on CEF and run BODY with its page, refs and actions."
  (declare (indent 1))
  `(romacs-agent-browser-tests--on-cef (list (cons "form.html" ,html))
     (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open
                                                   "url" (funcall url "form.html") "include" "none"))
            (page (gethash "page" open))
            (snapshot (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot "page" page "include" "elements")))
       (cl-flet ((ref (name) (should (romacs-agent-browser-tests--ref (gethash "elements" snapshot) name)))
                 (act (&rest args) (apply #'romacs-agent-browser-tests--call #'romacs-agent-browser--act
                                          "page" page args)))
         ,@body))))

(defun romacs-agent-browser-tests--raw-value (page expression)
  "Evaluate EXPRESSION on PAGE without a user gesture or the tool under test."
  (let ((reply (romacs-browser-call page "Runtime.evaluate" (list :expression expression :returnByValue t) 5)))
    (plist-get (plist-get reply :result) :value)))

(defun romacs-agent-browser-tests--blur (page)
  "Leave PAGE and wait for its window to lose focus without sending a gesture."
  (romacs-browser--focus page t)
  (romacs-browser--focus page nil)
  (should (romacs-agent-browser-tests--until
           (lambda () (romacs-agent-browser-tests--raw-value page "!document.hasFocus()")))))

(ert-deftest romacs-agent-browser-eval-leaves-a-blurred-page-alone-on-cef ()
  (romacs-agent-browser-tests--on-cef
      '(("read.html" . "<title>Inbox</title><script>let visits=0; onfocus=()=>visits++</script>"))
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open "url" (funcall url "read.html")))
           (page (gethash "page" open)))
      (romacs-agent-browser-tests--blur page)
      (should (equal (romacs-agent-browser-tests--raw-value page "visits = 0") 0))
      (should (equal (romacs-agent-browser-tests--value page "document.title") "Inbox"))
      (should (equal (romacs-agent-browser-tests--value page "[document.hasFocus(),visits].join()") "false,0")))))

(ert-deftest romacs-agent-browser-one-download-per-click-on-cef ()
  "Focus may return.  The page sees just three clicks and cannot save a fourth file."
  (romacs-agent-browser-tests--on-form
      "<input id=field><button onclick='save()'>Save</button>
<script>
field.focus();
let events = [], n = 0;
for (const type of ['focus','focusin','click','auxclick','dblclick','contextmenu','wheel','keydown','keypress','keyup',
                    'mousedown','mouseup','mousemove','mouseover','mouseout','mouseenter','mouseleave',
                    'pointerdown','pointerup','pointermove','pointerover','pointerout','pointerenter','pointerleave','pointercancel'])
  addEventListener(type, () => events.push(type), true);
function save() {
  const a = document.createElement('a');
  a.href = 'data:text/plain,hello';
  a.download = ++n + '.txt';
  a.click();
}
</script>"
    (let ((romacs-browser-download-directory (expand-file-name "saved" dir)))
      (romacs-agent-browser-tests--blur page)
      (should (equal (romacs-agent-browser-tests--raw-value page "events.length = 0") 0))
      (dolist (name '("1.txt" "2.txt" "3.txt"))
        (act "action" "click" "ref" (ref "Save"))
        (ert-info (name)
          (should (romacs-agent-browser-tests--until
                   (lambda () (file-exists-p (expand-file-name name romacs-browser-download-directory)))))))
      (let ((events (romacs-agent-browser-tests--raw-value page "save(); events")))
        (should (equal (seq-remove (lambda (type) (member type '("focus" "focusin"))) (append events nil))
                       '("click" "click" "click"))))
      (let ((fourth (expand-file-name "4.txt" romacs-browser-download-directory)))
        (should-not (romacs-agent-browser-tests--until (lambda () (file-exists-p fourth))))))))

(ert-deftest romacs-agent-browser-refused-input-stays-out-of-the-focused-field-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input id=behind name=Background><dialog id=box><input id=a name=Name value=Ada>
<fieldset disabled><input name=Coupon></fieldset><input name=Total readonly value=42></dialog>
<script>box.showModal()</script>"
    (should (eq t (romacs-agent-browser-tests--value page "document.activeElement === a")))
    (should-error (act "action" "type" "ref" (ref "Coupon") "text" "SAVE") :type 'user-error)
    (let ((err (should-error (act "action" "type" "ref" (ref "Background") "text" "X") :type 'user-error)))
      (should (string-match-p "Name" (error-message-string err))))
    (should-error (act "action" "press" "ref" (ref "Background") "text" "x") :type 'user-error)
    (should-error (act "action" "type" "ref" (ref "Total") "text" "") :type 'user-error)
    (should (equal (romacs-agent-browser-tests--value page "a.value") "Ada"))))

(ert-deftest romacs-agent-browser-unmarked-panel-traps-focus-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input name=Background><div><input id=mail name=Mail value=Ada></div>
<script>mail.select();document.addEventListener('focusin',e=>{if(e.target!==mail)mail.focus()})</script>"
    (dolist (pair '(("type" "x") ("type" "") ("press" "x")))
      (should-error (act "action" (car pair) "ref" (ref "Background") "text" (cadr pair)) :type 'user-error)
      (should (equal (romacs-agent-browser-tests--value page "mail.value") "Ada")))))

(ert-deftest romacs-agent-browser-blur-check-protects-the-invalid-field-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input id=zip name=Zip onblur='if(this.value===\"bad\")queueMicrotask(()=>{this.focus();this.select()})'>
<input id=city name=City>"
    (let* ((fill (vector (vector (ref "Zip") "bad") (vector (ref "City") "Athens")))
           (err (should-error (act "fill" fill) :type 'user-error)))
      (should (string-match-p "Focus is on .*Zip" (error-message-string err)))
      (should (equal (romacs-agent-browser-tests--value page "[zip.value,city.value].join()") "bad,")))))

(ert-deftest romacs-agent-browser-microtask-traps-the-first-key-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input name=Search onfocus='queueMicrotask(()=>{mail.focus();mail.select()})'><input id=mail name=Mail value=Ada>"
    (let ((err (should-error (act "action" "press" "ref" (ref "Search") "text" "x y") :type 'user-error)))
      (should (string-match-p "Focus is on .*Mail" (error-message-string err)))
      (should (equal (romacs-agent-browser-tests--value page "mail.value") "Ada")))))

(ert-deftest romacs-agent-browser-field-locks-before-input-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input name=Code value=old onfocus='queueMicrotask(()=>{this.readOnly=true})'>"
    (let ((err (should-error (act "action" "type" "ref" (ref "Code") "text" "x") :type 'user-error)))
      (should (string-match-p "read-only" (error-message-string err))))))

(ert-deftest romacs-agent-browser-refill-formatted-card-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input name=Card oninput='this.value=this.value.replace(/(.{4})(?=.)/g, &quot;$1 &quot;);cvc.focus()'>
<input id=cvc name=CVC><button onclick='paid.push(cvc.value)'>Pay</button>
<script>const paid=[]</script>"
    (dolist (code '("12" "123"))
      (act "fill" (vector (vector (ref "Card") "4242424242424242") (vector (ref "CVC") code))
           "action" "click" "ref" (ref "Pay")))
    (should (equal (romacs-agent-browser-tests--value page "paid.join()") "12,123"))))

(ert-deftest romacs-agent-browser-refill-after-document-write-on-cef ()
  (romacs-agent-browser-tests--on-form "<p>Loading</p>"
    (romacs-agent-browser-tests--value page
      "document.open(); document.write('<input name=Code oninput=nextField.focus()><input id=nextField name=Next>');
       document.close(); 1")
    (setq snapshot (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot "page" page "include" "elements"))
    (dotimes (_ 2)
      (let ((answer (act "action" "type" "ref" (ref "Code") "text" "one")))
        (should (string-match-p "text Code = one" (gethash "fields" answer)))))))

(ert-deftest romacs-agent-browser-focus-leaves-during-input-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input name=Code value=old onbeforeinput='event.preventDefault();nextField.focus()'><input id=nextField name=Next>"
    (let ((err (should-error (act "action" "type" "ref" (ref "Code") "text" "x") :type 'user-error)))
      (should (string-match-p "shows no change.*Next" (error-message-string err))))))

(ert-deftest romacs-agent-browser-earlier-input-cannot-hide-a-miss-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input id=code name=Code onbeforeinput='if(this.value){event.preventDefault();nextField.focus()}'>
<input id=nextField name=Next>"
    (let ((code (ref "Code")))
      (act "action" "type" "ref" code "text" "one")
      (should (equal (romacs-agent-browser-tests--value page "code.value") "one"))
      (let ((err (should-error (act "action" "type" "ref" code "text" "two") :type 'user-error)))
        (should (string-match-p "shows no change.*Next" (error-message-string err)))))))

(ert-deftest romacs-agent-browser-late-focus-protects-frame-draft-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input name=Comment onfocus='queueMicrotask(()=>{draft.focus();draft.select()})'>
<iframe id=editor title=Editor srcdoc='<input value=Ada>'></iframe>
<script>let draft;editor.onload=()=>draft=editor.contentDocument.querySelector('input')</script>"
    (dolist (action '("type" "press"))
      (should-error (act "action" action "ref" (ref "Comment") "text" "x") :type 'user-error)
      (should (equal (romacs-agent-browser-tests--value page "draft.value") "Ada")))))

(ert-deftest romacs-agent-browser-retry-with-the-overlay-ref-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input name=Search onfocus='visits++;overlay.hidden=false;overlay.focus()'>
<input id=overlay name=Query hidden><script>let visits=0</script>"
    (let* ((err (should-error (act "action" "type" "ref" (ref "Search") "text" "one") :type 'user-error))
           (message (error-message-string err)))
      (should (equal (romacs-agent-browser-tests--value page "[visits,overlay.value].join()") "1,"))
      (should (string-match "Focus is on \\([0-9]+\\) text Query" message))
      (let ((query (string-to-number (match-string 1 message))))
        (dolist (text '("one" "two")) (act "action" "type" "ref" query "text" text))
        (should (equal (romacs-agent-browser-tests--value page "overlay.value") "two"))))))

(ert-deftest romacs-agent-browser-press-never-follows-a-gone-ref-on-cef ()
  (romacs-agent-browser-tests--on-form "<input name=Old>"
    (let ((old (ref "Old")))
      (write-region "<input id=newField autofocus>" nil (expand-file-name "new.html" dir))
      (romacs-agent-browser-tests--call #'romacs-agent-browser--navigate "page" page "url" (funcall url "new.html"))
      (should (eq t (romacs-agent-browser-tests--value page "document.activeElement === newField")))
      (should-error (act "action" "press" "ref" old "text" "x") :type 'user-error)
      (should (equal (romacs-agent-browser-tests--value page "newField.value") "")))))

(ert-deftest romacs-agent-browser-invalid-fill-stops-before-send-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input id=day name=Day type=date value=2026-03-16><input id=qty name=Qty type=number value=4>
<button onclick='sent++'>Send</button><script>let sent=0, events=0; oninput=onchange=()=>events++</script>"
    (dolist (bad '(("Day" "12/31/2026") ("Qty" "four")))
      (should-error (act "fill" (vector (vector (ref (car bad)) (cadr bad))) "action" "click" "ref" (ref "Send"))
                    :type 'user-error))
    (should (equal (romacs-agent-browser-tests--value page "[day.value,qty.value,events,sent].join()")
                   "2026-03-16,4,0,0"))))

(ert-deftest romacs-agent-browser-select-keeps-the-chosen-option-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<select id=size name=Size><option value=b>Beta<option value=b>Gamma<optgroup disabled><option>Sold</select>"
    (act "action" "select" "ref" (ref "Size") "text" "Gamma")
    (should (equal (romacs-agent-browser-tests--value page "size.selectedIndex") 1))
    (should-error (act "action" "select" "ref" (ref "Size") "text" "Sold") :type 'user-error)
    (should (equal (romacs-agent-browser-tests--value page "size.selectedIndex") 1))))

(ert-deftest romacs-agent-browser-click-then-press-types-in-the-clicked-field-on-cef ()
  (romacs-agent-browser-tests--on-form "<input autofocus><input id=nextField name=Next>"
    (act "action" "click" "ref" (ref "Next"))
    (act "action" "press" "text" "a")
    (should (equal (romacs-agent-browser-tests--value page "nextField.value") "a"))))

(ert-deftest romacs-agent-browser-reports-field-changes-without-a-fill-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input type=checkbox name=Done><input name=Key><input type=file hidden name=File><button>Noop</button>"
    (should (equal (mapcar (lambda (answer) (gethash "changed" answer))
                           (list (act "action" "click" "ref" (ref "Done"))
                                 (act "action" "press" "ref" (ref "Key") "text" "a")
                                 (act "action" "upload" "ref" (ref "File") "files" (vector (expand-file-name "form.html" dir)))
                                 (act "action" "click" "ref" (ref "Noop"))))
                   '("fields" "fields" "fields" "nothing")))))

(ert-deftest romacs-agent-browser-native-fields-in-an-editor-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<div contenteditable=true>doc <input id=prop name=Prop value=old><textarea id=area name=Area>old</textarea></div>"
    (act "fill" (vector (vector (ref "Prop") "new") (vector (ref "Area") "newa")))
    (should (equal (romacs-agent-browser-tests--value page "[prop.value,window.area?.value].join()") "new,newa"))))

(ert-deftest romacs-agent-browser-field-unlocks-on-focus-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input name=Login readonly onfocus='this.readOnly=false' onblur='this.readOnly=true'><input name=Next>"
    (dolist (text '("me" "you"))
      (let ((answer (act "action" "type" "ref" (ref "Login") "text" text)))
        (should (string-match-p (concat "text Login = " text) (gethash "fields" answer))))
      (act "action" "click" "ref" (ref "Next")))))

(ert-deftest romacs-agent-browser-repeated-focus-forwarding-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<div role=combobox tabindex=0 aria-label=Wrap onfocus='inside.focus()'><input id=inside></div>"
    (dolist (key '("a" "b")) (act "action" "press" "ref" (ref "Wrap") "text" key))
    (should (equal (romacs-agent-browser-tests--value page "inside.value") "ab"))))

(ert-deftest romacs-agent-browser-clears-only-the-nested-editor-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<div id=outer contenteditable=true>parent<span contenteditable=true aria-label=Inner>child</span></div>"
    (act "action" "type" "ref" (ref "Inner") "text" "")
    (should (equal (romacs-agent-browser-tests--value page "outer.innerText") "parent"))))

(ert-deftest romacs-agent-browser-reports-partial-fill-on-cef ()
  (romacs-agent-browser-tests--on-form
      "<input name=First><input name=Day type=date><input name=Last><button>Send</button>"
    (let* ((fill (vector (vector (ref "First") "Ada") (vector (ref "Day") "tomorrow") (vector (ref "Last") "Li")))
           (err (should-error (act "fill" fill "action" "click" "ref" (ref "Send")) :type 'user-error))
           (message (error-message-string err)))
      (should (string-match-p (format "Already sent: fill %d.*not done.*%d.*click" (ref "First") (ref "Last")) message))
      (should (string-match-p "YYYY-MM-DD" message)))))

(provide 'romacs-agent-browser-act-tests)
;;; romacs-agent-browser-act-tests.el ends here
