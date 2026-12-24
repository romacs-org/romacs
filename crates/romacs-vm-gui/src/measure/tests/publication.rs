//! Coverage and cost of publishing rows with tall display elements.
use super::*;

fn document(setup: &str) -> Hosted {
    let mut h = hosted();
    h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(h.vm.open_display());
    h.eval(&format!(r#"(progn
      (setq truncate-lines nil truncate-partial-width-windows nil
            auto-hscroll-mode nil buffer-invisibility-spec t)
      (let ((pic (propertize "pic" 'display
                   '(image :type svg :data "<svg xmlns='http://www.w3.org/2000/svg' width='24' height='200'><rect width='24' height='200'/></svg>"))))
        {setup}))"#));
    h
}

/// Extra rows are harmless. A synthetic end row where the next line of
/// text should be is visible as a blank strip, even if its own height
/// happens to reach the bottom.
fn fills(h: &mut Hosted) {
    let paint = h.paint();
    let body: u32 = h.eval("(window-body-height nil t)").parse().unwrap();
    let last = paint.rows.last().unwrap();
    assert!(last.y + last.height >= px::of(body), "{body} {:?}", paint.rows);
    let frame = h.vm.frame_snapshot(h.width, h.height).unwrap();
    assert!(last.start < frame.windows[0].snapshot.text.utf8.len(), "{last:?}");
}

#[test]
fn truncated_tail_images_cannot_fill_the_window() {
    let mut h = document(r#"
      (setq truncate-lines t)
      (dotimes (_ 60) (insert (make-string 90 ?x) pic "\n"))
      (goto-char 1) (set-window-start nil 1)"#);
    fills(&mut h);
    h.eval("(set-window-hscroll nil 3)");
    fills(&mut h);
}

#[test]
fn a_wrapped_start_owes_no_height_for_the_image_above_it() {
    let mut h = document(r#"
      (insert pic (make-string 100 ?x) "\n")
      (dotimes (_ 80) (insert "body\n"))
      (goto-char 93) (set-window-start nil 93)"#);
    fills(&mut h);
    assert_eq!(h.eval("(window-start)"), "93");
}

#[test]
fn only_images_still_shown_after_folding_and_replacement_pay_for_rows() {
    let mut h = document(r#"
      (insert "outside\n")
      (dotimes (_ 30) (insert pic "\n"))
      (put-text-property 9 89 'invisible t)
      (dotimes (i 10) (overlay-put (make-overlay (+ 89 (* 4 i)) (+ 92 (* 4 i))) 'display "x"))
      (dotimes (_ 80) (insert "body\n"))
      (narrow-to-region 9 (1- (point-max)))
      (goto-char 9) (set-window-start nil 9)"#);
    fills(&mut h);
    assert!(h.paint().rows.len() > 10);
}

#[test]
fn scrolling_through_images_counts_the_hidden_pixels_once() {
    let mut h = document(r#"
      (dotimes (_ 120) (insert pic "\n"))
      (goto-char 1) (set-window-start nil 1)
      (set-window-vscroll nil 185 t)"#);
    fills(&mut h);
    assert_eq!(h.eval("(window-vscroll nil t)"), "185");
    let frame = h.vm.frame_snapshot(h.width, h.height).unwrap();
    let w = &frame.windows[0].snapshot;
    assert!(w.images.len() <= ((w.height + w.vscroll_px).div_ceil(200) + 1) as usize, "{} images", w.images.len());
}

#[test]
fn two_windows_charge_the_same_images_against_their_own_heights() {
    let mut h = document(r#"
      (dotimes (_ 90) (insert pic "\n"))
      (goto-char 1) (delete-other-windows)
      (let ((other (split-window-below 6)))
        (set-window-start other 1) (set-window-start nil 1))"#);
    h.paint();
    let frame = h.vm.frame_snapshot(h.width, h.height).unwrap();
    let mut counts = vec![];
    for w in frame.windows.iter().map(|w| &w.snapshot).filter(|w| !w.images.is_empty()) {
        counts.push((w.height, w.images.len()));
    }
    counts.sort_unstable();
    assert_eq!(counts.len(), 2);
    assert!(counts[0].1 < counts[1].1, "{counts:?}");
    for (height, count) in counts { assert_eq!(count, height.div_ceil(200) as usize, "window height {height}"); }
}

#[test]
fn images_share_rows_but_a_wrapped_gallery_can_fill_the_whole_view() {
    let mut h = document(r#"
      (setq word-wrap t)
      (dotimes (_ 40) (insert pic " " pic " " pic "\n"))
      (goto-char 1) (set-window-start nil 1)"#);
    fills(&mut h);
    h.eval(r#"(let ((pic (buffer-substring 1 4))) (goto-char 1) (dotimes (_ 80) (insert pic " "))
               (goto-char 1) (set-window-start nil 1))"#);
    fills(&mut h);
    let frame = h.vm.frame_snapshot(h.width, h.height).unwrap();
    assert_eq!(frame.windows[0].snapshot.text.utf8.lines().count(), 1);
}

/// A fresh conversion must skip each fold, not restart at its header
/// every time a raw line budget happens to end inside its body.
#[test]
fn editing_a_folded_outline_keeps_one_walk() {
    let mut h = hosted();
    h.eval(r#"(progn (setq romacs-display-check nil buffer-invisibility-spec '((outline . t)))
      (dotimes (i 60)
        (insert (format "* Heading %03d\n" i))
        (let ((s (point)))
          (dotimes (_ 100) (insert "body text\n"))
          (put-text-property (1- s) (1- (point)) 'invisible 'outline)))
      (goto-char 1) (set-window-start nil 1))"#);
    h.paint();
    h.eval(r#"(progn (insert "x") (romacs--display-stats t))"#);
    let paint = h.paint();
    assert!(paint.rows.len() > 10);
    let walks: usize = h.eval("(cdr (assq 'window-texts (romacs--display-stats)))").parse().unwrap();
    assert!((1..=2).contains(&walks), "{walks} walks for one edit");
}

/// The painted end and last row agree with motion, even when the
/// whole screen holds only two or three of the requested lines.
#[test]
fn tall_image_queries_follow_the_painted_window_in_both_directions() {
    let mut h = document(r#"
      (dotimes (_ 15) (insert pic "\n"))
      (goto-char 1) (set-window-start nil 1)"#);
    let end = h.eval("(window-end nil t)");
    let paint = h.paint();
    assert_eq!(end, h.eval("(window-end)"));
    let last = paint.rows.last().unwrap();
    let pos = 1 + (paint.rows.len() - 1) * 4;
    assert_eq!(h.eval(&format!("(cdr (nth 2 (posn-at-point {pos})))")), px::truncate(last.y).to_string());
    for pos in [41, 5] {
        h.eval(&format!("(goto-char {pos})"));
        let paint = h.paint();
        assert!(paint.cursor.is_some(), "point {pos} is off the screen");
        assert_eq!(h.eval("(<= (window-start) (point) (1- (window-end)))"), "t");
    }
}
