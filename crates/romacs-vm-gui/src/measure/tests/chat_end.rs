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

/// A chat in another window, scrolled from this one, holds still and comes
/// back as one scrolled by hand.
#[test]
fn a_chat_scrolled_from_another_window_leaves_its_end_and_comes_back() {
    let mut h = chat(90);
    h.eval("(progn (setq foot-test-chat (selected-window)) (select-window (next-window)))");
    h.paint();
    let on_chat = |h: &mut Hosted, form: &str| h.eval(&format!("(with-current-buffer (window-buffer foot-test-chat) {form})"));
    let place = "(list (window-start foot-test-chat) (window-vscroll foot-test-chat t))";
    let follows = "(= (window-point foot-test-chat) (point-max))";
    let add = "(save-excursion (goto-char romacs-agent-log--end) (insert \"more\n\"))";
    on_chat(&mut h, "(romacs-agent-log-foot-show-end foot-test-chat)");
    h.paint();
    for lines in ["1", "nil"] {
        assert_eq!(on_chat(&mut h, follows), "t", "before {lines}");
        h.eval(&format!("(progn (setq this-command 'scroll-other-window-down) (scroll-other-window-down {lines}))"));
        h.paint();
        let held = h.eval(place);
        for _ in 0..4 {
            on_chat(&mut h, add);
            h.paint();
            assert_eq!(h.eval(place), held, "up by {lines}");
        }
        for _ in 0..3 {
            h.eval("(progn (setq this-command 'scroll-other-window) (condition-case nil (scroll-other-window) (error nil)))");
            h.paint();
        }
    }
    on_chat(&mut h, add);
    h.paint();
    assert_eq!(on_chat(&mut h, follows), "t", "back at the end");
}

/// The end comes into view under a reader who selects or searches there:
/// point is theirs.
#[test]
fn a_scroll_to_the_end_leaves_a_point_in_use() {
    for (using, back) in [("nil", true), ("(progn (setq transient-mark-mode t) (push-mark (- (point) 4) t t))", false), ("(setq isearch-mode \" Isearch\")", false)] {
        let mut h = chat(90);
        scrolls(&mut h, "(romacs-scroll-pixels -30)");
        h.eval(&format!("(progn (goto-char romacs-agent-log--end) (forward-line -6) {using})"));
        h.paint();
        let point = h.eval("(point)");
        scrolls(&mut h, "(romacs-scroll-pixels 30)");
        assert_eq!(h.eval("(pos-visible-in-window-p (point-max))"), "t", "{using}");
        assert_eq!(follows(&mut h), back, "{using}");
        assert_eq!(h.eval("(point)") == point, !back, "{using}");
    }
}

/// Up is away from the end, though that still shows.
#[test]
fn a_scroll_up_never_goes_back_to_the_end() {
    let mut h = chat(90);
    h.eval("(progn (setq this-command 'recenter-top-bottom) (goto-char romacs-agent-log--end) (forward-line -4) (recenter 12))");
    h.paint();
    let point = h.eval("(point)");
    scrolls(&mut h, "(scroll-down 2)");
    assert_eq!(h.eval("(pos-visible-in-window-p (point-max))"), "t");
    assert_eq!(h.eval("(point)"), point);
    let place = h.eval(PLACE);
    says(&mut h, "more\n");
    assert_eq!(h.eval(PLACE), place);
}

/// The last a narrowed chat shows is not its end: not for a scroll, not for
/// who asks whether the end shows, and not for a composer that grows.
#[test]
fn the_last_a_narrowed_chat_shows_is_not_its_end() {
    let mut h = chat(90);
    h.eval("(progn (goto-char 1) (narrow-to-region 1 401) (set-window-start nil 1) (setq this-command 'narrow-to-region))");
    h.paint();
    scrolls(&mut h, "(scroll-up 70)");
    assert_eq!(h.eval("(list (pos-visible-in-window-p (point-max)) (= (point) (point-max)))"), "(t nil)");
    assert_eq!(h.eval("(romacs-agent-log-foot-at-end-p nil)"), "nil");
    // The end would show here, were it not hidden.
    h.eval("(progn (widen) (goto-char 761) (narrow-to-region 601 781) (set-window-start nil 741))");
    h.paint();
    h.eval("(romacs-agent-log-foot-cover (selected-window) 120)");
    h.paint();
    assert_eq!(h.eval("(list (window-start) (window-vscroll nil t) (point))"), "(741 0 761)");
}

/// How a reader who had scrolled up is back at the end: the chat shows it,
/// as when it opens, or is drawn afresh with its end showing.
const SHOWN: &str = "(progn (setq this-command 'self-insert-command) (romacs-agent-log-foot-show-end (selected-window)))";
const REFILLED: &str = r"(let* ((_ (progn (setq this-command 'self-insert-command) (romacs-agent-log-foot-show-end (selected-window))))
    (saved (romacs-agent-log--save-windows)) (end (- romacs-agent-log--end 1)) (input (- romacs-agent-log--input 1)) (text (buffer-string)))
    (erase-buffer) (insert text)
    (set-marker romacs-agent-log--end (1+ end)) (set-marker romacs-agent-log--input (1+ input))
    (romacs-agent-log-foot-place) (romacs-agent-log--restore-windows saved))";

/// The chat put its window at the end, and up from there is up, though the
/// reader last scrolled far above. A composer taller than the window has
/// its row hold point as that leaves the bottom.
#[test]
fn a_scroll_up_from_an_end_taller_than_the_window_leaves_it() {
    for back in [SHOWN, REFILLED] {
        let mut h = chat(900);
        scrolls(&mut h, "(romacs-scroll-pixels -9000)");
        h.eval(back);
        h.paint();
        assert_eq!(h.eval("(= (point) (point-max))"), "t", "{back}");
        scrolls(&mut h, "(romacs-scroll-pixels -200)");
        let up = h.eval(PLACE);
        says(&mut h, &"more\n".repeat(60));
        assert_eq!(h.eval(PLACE), up, "{back}");
    }
}

/// The same where the end still shows after the scroll, less being said
/// above it: point stays where the reader put it.
#[test]
fn a_scroll_up_after_the_chat_went_to_its_end_leaves_point() {
    for back in [SHOWN, REFILLED] {
        let mut h = chat(90);
        scrolls(&mut h, "(romacs-scroll-pixels -9000)");
        h.eval(back);
        h.paint();
        h.eval("(progn (setq this-command 'previous-line) (goto-char romacs-agent-log--end) (forward-line -4))");
        h.paint();
        let start = h.eval("(window-start)");
        h.eval("(save-excursion (forward-line -12) (delete-region (point) (progn (forward-line 8) (point))))");
        h.paint();
        assert_eq!(h.eval("(window-start)"), start, "{back}");
        let point = h.eval("(point)");
        scrolls(&mut h, "(scroll-down 2)");
        assert_eq!(h.eval("(list (point) (pos-visible-in-window-p (point-max)))"), format!("({point} t)"), "{back}");
    }
}
