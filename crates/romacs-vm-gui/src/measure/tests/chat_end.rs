//! A chat's window follows its end until the reader scrolls up.
use super::*;

const PLACE: &str = "(list (window-start) (window-vscroll nil t))";

/// A floating chat of 200 lines over a composer COVERED pixels high, with
/// rows of its page's own below what it says, as a real one has.
fn chat(covered: i64) -> Hosted {
    let mut h = hosted_with(Some((900, 900)));
    h.eval(&format!(r#"(progn (require 'romacs-agent-log) (romacs-agent-log-mode) (setq inhibit-read-only t header-line-format nil)
        (erase-buffer) (dotimes (i 200) (insert (format "%03d\n" i)))
        (setq romacs-agent-log--floating t romacs-agent-log--end (copy-marker (point)))
        (insert "\n\nrule\n") (setq romacs-agent-log--input (copy-marker (point))) (insert romacs-agent-log-foot-row)
        (dolist (marker (list romacs-agent-log--end romacs-agent-log--input)) (set-marker-insertion-type marker t))
        (romacs-agent-log-foot-cover (selected-window) {covered}) (romacs-agent-log-foot-show-end nil))"#));
    h.paint();
    h
}

/// What the chat says next, painted: whole lines at its end, or words on
/// its last line, before the newline as a stream puts them.
fn says(h: &mut Hosted, text: &str) {
    let back = i32::from(!text.ends_with('\n'));
    h.eval(&format!("(save-excursion (goto-char (- romacs-agent-log--end {back})) (insert {text:?}))"));
    h.paint();
}

/// A command that scrolls, as the reader gives it, painted.
fn scrolls(h: &mut Hosted, form: &str) {
    h.eval(&format!("(progn (setq this-command 'mwheel-scroll) (condition-case nil {form} (error nil)))"));
    h.paint();
}

fn follows(h: &mut Hosted) -> bool {
    h.eval("(and (= (window-point) (point-max)) (pos-visible-in-window-p (point-max)))") == "t"
}

/// Scrolled up by anything, a chat that streams leaves the text where it is.
/// Back at its end, it goes along again.
#[test]
fn a_streaming_chat_holds_still_for_a_reader_who_scrolled_up() {
    for covered in [30, 90, 260] {
        let mut h = chat(covered);
        for up in ["(romacs-scroll-pixels -1)", "(romacs-scroll-pixels -7)", "(romacs-scroll-pixels -60)", "(scroll-down 1)", "(scroll-down 3)", "(scroll-down)"] {
            says(&mut h, "more\n");
            assert!(follows(&mut h), "{covered} covered, before {up}");
            let end = h.eval(PLACE);
            scrolls(&mut h, up);
            let place = h.eval(PLACE);
            assert_ne!(place, end, "{covered} covered, {up} moves the text");
            // Redisplay for other reasons than the scroll comes with its command still the last.
            // More than a window of it at once: the last words leave the view.
            let long = "\nmore".repeat(40);
            for text in ["one", " two", &long, "\n", "three\n", "four\nfive\nsix", "\n"] {
                says(&mut h, text);
                assert_eq!(h.eval(PLACE), place, "{covered} covered, {up}, then {text:?}");
            }
            // Not yet back, by a pixel or more: it still holds.
            scrolls(&mut h, "(romacs-scroll-pixels 1)");
            let place = h.eval(PLACE);
            says(&mut h, "eight\n");
            assert_eq!(h.eval(PLACE), place, "{covered} covered, {up} and one back");
            scrolls(&mut h, "(romacs-scroll-pixels 9000)");
        }
        says(&mut h, "more\n");
        assert!(follows(&mut h), "back at the end");
        // By the command that goes there.
        scrolls(&mut h, "(scroll-down)");
        h.eval("(progn (setq this-command 'end-of-buffer) (goto-char (point-max)))");
        h.paint();
        says(&mut h, "more\n");
        assert!(follows(&mut h), "sent to the end");
    }
}

/// Keys that move point among the last words are no scroll: they do not
/// send point to the end though that shows.
#[test]
fn a_key_near_a_chat_s_end_leaves_point() {
    let mut h = chat(90);
    h.eval("(progn (setq this-command 'previous-line) (goto-char romacs-agent-log--end) (forward-line -3) (recenter -8))");
    h.paint();
    let point = h.eval("(point)");
    says(&mut h, "more\n");
    assert_eq!(h.eval("(point)"), point);
}
