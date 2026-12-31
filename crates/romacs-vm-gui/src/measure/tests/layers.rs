//! Romacs's layers (lisp/ui/romacs-layer.el) are as large as their text is
//! painted: a size measured is held against the window shown at it.
use super::*;

#[test]
fn opening_a_focusable_layer_keeps_point_at_the_end_of_a_long_draft() {
    let mut h = windowed();
    h.eval(r#"(progn (require 'romacs-layer) (fset 'make-frame #'romacs--create-frame)
        (let ((buf (get-buffer-create " *draft*")))
          (with-current-buffer buf
            (setq mode-line-format nil)
            (dotimes (_ 29) (insert "line\n"))
            (insert "end"))
          (select-window (frame-root-window
                          (romacs-layer-show buf :position 'center :columns 40 :lines 10
                                             :parameters '((romacs-layer-interaction . focusable)))))
          (goto-char (point-max))))"#);
    let snapshot = h.vm.frame_snapshot(h.width, h.height).unwrap();
    let (_, ends) = h.engine.borrow_mut().layout_children(&snapshot, 1, None).unwrap();
    h.vm.display_apply_layout(&ends).unwrap();
    assert_eq!(h.eval("(eobp)"), "t");
    assert_eq!(h.eval("(> (window-start) (point-min))"), "t");
}

/// A line as long as the layer is wide wraps, for its wrap mark's cell:
/// measured over the whole width, its last row was not counted.
#[test]
fn a_layer_of_its_texts_size_paints_all_of_it() {
    let mut h = windowed();
    h.eval("(progn (require 'romacs-layer) (fset 'make-frame #'romacs--create-frame)
        (setq buf (get-buffer-create \" *layer-probe*\"))
        (with-current-buffer buf (romacs-layer-wrap-words) (setq mode-line-format nil))
        (defun shown (length)
          (with-current-buffer buf (erase-buffer) (insert (make-string length ?x) \"\nend\"))
          (let* ((size (romacs-layer-text-size buf 40 12))
                 (window (frame-root-window (romacs-layer-show buf :position 'center :columns (car size) :lines (cdr size)))))
            (list size (= (cdr (window-text-pixel-size window)) (window-body-height window t))))))");
    assert_eq!(h.eval("(mapcar #'shown '(38 39 40 78 79))"), "(((39 . 2) t) ((40 . 2) t) ((40 . 3) t) ((40 . 3) t) ((40 . 4) t))");
}

/// The keys were the last line of what the viewer shows. A frame half a
/// screen wide or less grants it less than was measured, and an image zoomed
/// is larger than it: either pushed them out of view.
#[test]
fn a_viewer_keeps_its_keys_however_narrow_or_zoomed_it_is() {
    let dir = tempfile::tempdir().unwrap();
    let (text, image) = (dir.path().join("words.txt"), dir.path().join("small-image-with-a-long-name-".repeat(3) + ".png"));
    std::fs::write(&text, "some words and longer ones to be wrapped ".repeat(17) + "\n").unwrap();
    // Emoji are painted wider than their columns.
    let emoji = dir.path().join("🎉".repeat(12) + ".png");
    for image in [&image, &emoji] {
        std::fs::copy(concat!(env!("CARGO_MANIFEST_DIR"), "/harness/fixtures/images/plain.png"), image).unwrap();
    }
    for width in [450, 800] {
        let mut h = hosted_with(Some((width, 700)));
        h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
        assert!(h.vm.open_display());
        h.eval("(progn (require 'romacs-attach) (fset 'make-frame #'romacs--create-frame)
            (defun shown (file zoom)
              (setq romacs-attach--view (list :thing file :siblings nil :context nil :zoom zoom))
              (romacs-attach--view-show)
              (let ((w (get-buffer-window romacs-attach--view-buffer t)))
                ;; Its footer's words, whether that is a line in the frame, and all else above it.
                (list (string-search \"q close\" (with-selected-window w (format-mode-line mode-line-format)))
                      (and (>= (window-mode-line-height w) (frame-char-height))
                           (<= (+ (cdr (frame-position (window-frame w))) (frame-pixel-height (window-frame w))) (frame-pixel-height)))
                      (>= (window-body-height w t) (cdr (window-text-pixel-size w)))))))");
        let shown = h.eval(&format!("(list (shown {text:?} 1.0) (shown {image:?} 1.0) (shown \"{}\" 1.0) (seq-take (shown {image:?} 400.0) 2))", emoji.display()));
        assert_eq!(shown, "((0 t t) (0 t t) (0 t t) (0 t))", "{width}");
    }
}

/// The footer was counted as one line of plain columns. A taller or wider face
/// than the frame's cut its last key midway, covered the last line of a text
/// and left that text whole below it.
#[test]
fn a_viewers_footer_is_painted_whole_below_its_text() {
    let dir = tempfile::tempdir().unwrap();
    let text = dir.path().join("long.txt");
    std::fs::write(&text, "a line of a long note\n".repeat(60)).unwrap();
    let image = concat!(env!("CARGO_MANIFEST_DIR"), "/harness/fixtures/images/plain.png");
    let mut wrong = vec![];
    for (face, height) in [("default", "220"), ("romacs-popup", "1.5"), ("help-key-binding", "1.5")] {
        let mut h = hosted_with(Some((1100, 700)));
        h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
        assert!(h.vm.open_display());
        h.eval(&format!("(progn (require 'romacs-attach) (fset 'make-frame #'romacs--create-frame) (set-face-attribute '{face} nil :height {height}))"));
        for file in [text.to_str().unwrap(), image] {
            h.eval(&format!("(progn (redisplay t) (setq romacs-attach--view (list :thing {file:?} :siblings nil :context nil :zoom 1.0)) (romacs-attach--view-show))"));
            let (keys, end) = viewer_painted(&mut h);
            if !keys.ends_with("copy path") || end > 0.0 { wrong.push(format!("{face} {file}: {keys:?}, text {end} pixels into it")); }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// The footer as far as it is whole in the viewer's window, and how far
/// below that footer's top its text ends.
fn viewer_painted(h: &mut Hosted) -> (String, f32) {
    let snapshot = h.vm.frame_snapshot(h.width, h.height).unwrap();
    let window = snapshot.children.last().unwrap().windows[0].snapshot.clone();
    let (frames, _) = h.engine.borrow_mut().layout_children(&snapshot, 1, None).unwrap();
    let id = window.id.cast_signed();
    let glyphs = |role: GlyphRowRole| frames.last().unwrap().glyph_list().iter().filter_map(move |g| match g {
        FrameGlyph::Char { window_id, char, x, y, width, height, row_role, .. }
            if window_id.get() == id && *row_role == role => Some((*char, *x, *y, x + width, y + height)),
        _ => None,
    }).collect::<Vec<_>>();
    let (text, footer) = (glyphs(GlyphRowRole::Text), glyphs(GlyphRowRole::ModeLine));
    let left = text.iter().map(|g| g.1).fold(f32::INFINITY, f32::min);
    let top = footer.iter().map(|g| g.2).fold(f32::INFINITY, f32::min);
    let end = text.iter().map(|g| g.4).fold(0.0, f32::max);
    (footer.iter().filter(|g| g.3 <= left + px::of(window.width)).map(|g| g.0).collect(), end - top)
}

/// which-key counts lines. Its panel cut the last ones of a taller script or
/// key face, and in a low frame no page was short enough to show them.  A
/// wider face cut the names in a page's last column.
#[test]
fn a_which_key_page_shows_all_of_its_keys() {
    let mut h = hosted_with(Some((1100, 400)));
    h.vm.set_display_host(Some(Box::new(crate::fonts::Display::new().unwrap())));
    assert!(h.vm.open_display());
    h.eval("(progn (require 'romacs-popup) (require 'which-key) (fset 'make-frame #'romacs--create-frame)
        (setq which-key-popup-type 'custom which-key-custom-show-popup-function #'romacs-popup-which-key-show
              which-key-custom-hide-popup-function #'romacs-popup-which-key-hide
              which-key-custom-popup-max-dimensions-function #'romacs-popup-which-key-max-dimensions)
        (defun shown (count name)
          (let ((map (make-sparse-keymap)) (keys 0) (whole t))
            (dotimes (i count) (define-key map (vector (+ ?a i)) (cons (format name i) #'ignore)))
            (which-key--create-buffer-and-show nil map nil \"keys\")
            (dotimes (page (which-key--pages-num-pages which-key--pages-obj))
              (when (> page 0) (which-key--show-page 1))
              (let ((w (frame-root-window (romacs-layer--frame-of which-key--buffer))))
                (setq keys (+ keys (car (which-key--pages-keys/page which-key--pages-obj)))
                      whole (and whole (>= (window-body-height w t) (cdr (window-text-pixel-size w)))
                                 (>= (window-body-width w t) (car (window-text-pixel-size w nil nil 10000)))))))
            (which-key--hide-popup)
            (list keys whole))))");
    let shown = h.eval("(list (shown 24 \"打开文件 %d\") (progn (set-face-attribute 'which-key-key-face nil :height 1.25) (shown 90 \"command %d\"))
        (progn (set-face-attribute 'which-key-command-description-face nil :height 1.25) (shown 90 \"command %d\")))");
    assert_eq!(shown, "((24 t) (90 t) (90 t))");
}

/// A menu had one line a row: rows in a taller font or script hid its last
/// ones, and one cut by its room had its mark on a row that was not shown.
#[test]
fn a_menu_of_tall_rows_shows_its_last_one_or_marks_where_it_is_cut() {
    let mut h = windowed();
    h.eval("(progn (require 'romacs-click-menu) (fset 'make-frame #'romacs--create-frame)
        (set-face-attribute 'romacs-popup-description nil :height 1.5)
        (defun shown (count)
          (with-current-buffer (get-buffer-create \" *menu-probe*\")
            (romacs-click-menu-mode)
            (setq romacs-click-menu--place '(0 . 0))
            (let* ((w (frame-root-window (romacs-click-menu--show
                                          (mapcar (lambda (i) (romacs-click-menu--row :kind 'item :label (format \"Item %d\" i)))
                                                  (number-sequence 1 count)))))
                   (mark (seq-some (lambda (o) (and (overlay-get o 'romacs-click-menu-edge) (overlay-end o)))
                                   (overlays-in (point-min) (point-max))))
                   (end (or mark (point-max))))
              (list (and mark t) (>= (window-body-height w t) (cdr (window-text-pixel-size w (point-min) end)))
                    ;; No row more would have been shown whole.
                    (or (null mark) (< (window-body-height w t) (cdr (window-text-pixel-size w (point-min) (+ end 2))))))))))");
    assert_eq!(h.eval("(mapcar #'shown '(4 40))"), "((nil t t) (t t t))");
}
