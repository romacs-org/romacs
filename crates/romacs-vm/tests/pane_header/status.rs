//! A build's status and the tab that shares its pane.
use super::{eval, segment_text, segments, session, shown};

#[test]
fn a_split_remeasures_the_process_before_the_first_paint() {
    let mut vm = session("pill");
    eval(&mut vm, r#"(progn (setq romacs-pane-header-segments '(tab right-align process header-line))
        (setq-local mode-line-process '(:eval (if (> (window-width) 60) "failed · 1 error · 1 warning" "failed"))
                    header-line-format "? keys"))"#);
    assert!(shown(&mut vm).contains("1 warning"));
    eval(&mut vm, "(split-window-right 40)");
    let text = shown(&mut vm);
    assert!(text.ends_with("failed  ? keys"), "{text}");
}

#[test]
fn a_visit_keeps_the_return_status_and_menu() {
    let mut vm = session("pill");
    eval(&mut vm, r#"(progn (setq romacs-pane-header-segments '((return :var back) tab right-align process header-line))
        (rename-buffer "*compilation*")
        (setq-local back "C-c C-c back  " mode-name "Compilation" buffer-read-only t
                    romacs-pane-header--mode-icon "⚙ " header-line-format (list (propertize "?" 'face 'help-key-binding 'romacs-pane-reserve t) " keys")))"#);
    for (width, status) in [(40, "failed"), (57, "1 error · 1 warning"), (72, "1 error · 1 warning")] {
        eval(&mut vm, &format!("(progn (delete-other-windows) (split-window-right {width}) (setq-local mode-line-process \"{status}\"))"));
        for placement in ["embed", "below"] {
            eval(&mut vm, &format!("(setq-local romacs-pane-header '{placement})"));
            let text = shown(&mut vm);
            // At 57 the full name and menu leave one count in the shared row.
            let expected = if placement == "embed" && width == 57 { "1 error  ? keys" } else { status };
            assert!(text.starts_with("C-c C-c back") && text.contains(expected), "{text}");
            assert_eq!(text.ends_with("? keys"), placement == "embed", "{text}");
        }
    }
}

#[test]
fn column_keys_open_at_the_text_like_embedded_keys() {
    let mut vm = session("pill");
    eval(&mut vm, r#"(progn (setq romacs-pane-header-segments '(tab right-align
        (view-first :var primary :priority 45) (view-help :var menu :priority 50)))
        (setq-local primary "  m mark ·" menu " ? keys"))"#);
    assert_eq!(segment_text(&mut vm, "view-first"), "m mark ·");
    assert_eq!(segment_text(&mut vm, "view-help"), " ? keys");
    eval(&mut vm, "(setq-local primary nil)");
    assert_eq!(segment_text(&mut vm, "view-help"), "? keys");
}

/// A free-form status is capped. A build gives up whole counts before
/// its outcome, while optional actions and the branch yield first.
#[test]
fn a_long_process_status_never_takes_the_tab() {
    let mut vm = session("pill");
    eval(&mut vm, "(progn (setq romacs-pane-header-segments '(tab right-align process (view-help :var hints :priority 50) (vc :priority 40)))
                     (setq-local mode-name \"M\" vc-mode \" Git:main\" hints \"  RET open · ? keys\" mode-line-process (make-string 60 ?p)))");
    assert_eq!(segment_text(&mut vm, "process"), format!("{}…", "p".repeat(39)));
    assert!(shown(&mut vm).contains("RET open"));
    eval(&mut vm, "(split-window-right 27)");
    let text = shown(&mut vm);
    assert!(text.ends_with("pppp…"), "{text}");
    eval(&mut vm, "(delete-other-windows)");
    eval(&mut vm, r#"(progn (rename-buffer "*romacs-agent compilation*")
        (setq-local mode-name nil mode-line-process "running · 12 errors · 345 warnings"))"#);
    vm.set_frame_geometry(640, 876, 25, 10).unwrap();
    let header = vm.frame_snapshot(640, 876).unwrap().pane_headers.unwrap().headers.remove(0);
    assert_eq!(romacs_layout_input::band_columns(header.width, 10), 61);
    assert!(header.text.utf8.contains("running · 12 errors") && !header.text.utf8.contains("345") && !header.text.utf8.contains("RET open"), "{:?}", header.text.utf8);
    vm.set_frame_geometry(300, 876, 25, 10).unwrap();
    for layout in ["(tab right-align process (vc :priority 40))", "(tab right-align (wide :var mode-line-process))"] {
        eval(&mut vm, &format!("(setq romacs-pane-header-segments '{layout})"));
        let header = vm.frame_snapshot(300, 876).unwrap().pane_headers.unwrap().headers.remove(0);
        let names = segments(&header);
        assert!(!names.contains(&"vc".into()), "{names:?}");
        if layout.contains("align process") { assert!(header.text.utf8.ends_with("running"), "{:?}", header.text.utf8); }
        let tab = header.marks.segments.iter().find(|s| s.name == "tab").unwrap();
        let places = header.places(&vec![10.0; header.text.utf8.chars().count()]);
        let chars = header.text.utf8[..tab.bytes.end].chars().count();
        assert!(places[..chars].iter().all(Option::is_some), "the tab whole: {:?}", header.text.utf8);
    }
}

#[test]
fn the_process_follows_focus_without_a_refresh() {
    let mut vm = session("pill");
    eval(&mut vm, r#"(progn (setq romacs-pane-header-segments '(tab right-align process)
                           romacs-pane-header-inactive-segments romacs-pane-header-segments)
        (setq-local mode-line-process '(:eval (if (mode-line-window-selected-p) "selected" "other")))
        (split-window-right))"#);
    let first = |vm: &mut romacs_vm::Vm| super::headers(vm).headers.into_iter().find(|h| h.x == 0).unwrap().text.utf8;
    assert!(first(&mut vm).ends_with("selected"));
    eval(&mut vm, "(other-window 1)");
    let text = first(&mut vm);
    assert!(text.ends_with("other"), "{text}");
}

#[test]
fn a_menu_survives_whole_and_a_visit_url_yields() {
    let mut vm = session("pill");
    eval(&mut vm, r#"(progn (setq romacs-pane-header-segments '((return :var back) tab right-align process header-line))
        (rename-buffer "*compilation*")
        (setq-local mode-name "Compilation" buffer-read-only t romacs-pane-header--mode-icon "⚙ "
            mode-line-process "failed · 1 error · 1 warning"
            header-line-format (list (propertize "RET" 'face 'help-key-binding) " open · "
                                     (propertize "?" 'face 'help-key-binding 'romacs-pane-reserve t) " keys"))
        (split-window-right 27))"#);
    let text = shown(&mut vm);
    assert!(text.ends_with("failed  ? keys"), "{text}");
    eval(&mut vm, r#"(setq-local mode-line-process
        (list :propertize (concat "3 matches · " (propertize "failed" 'romacs-pane-reserve t)) 'help-echo "Failed"))"#);
    let text = shown(&mut vm);
    assert!(text.ends_with("failed  ? keys") && !text.contains("matches"), "{text}");
    eval(&mut vm, r#"(setq-local mode-line-process
        (list " Private · " (propertize "Insert" 'romacs-pane-reserve t) " 150%% Ad:4"))"#);
    let text = shown(&mut vm);
    assert!(text.ends_with("Insert  ? keys"), "{text}");
    eval(&mut vm, r#"(progn (delete-other-windows) (split-window-right 72)
        (setq-local back "C-c C-c back  " mode-line-process " Normal"
                    header-line-format (concat "https://" (make-string 90 ?a))))"#);
    let text = shown(&mut vm);
    assert!(text.contains("*compilation*") && text.contains("Normal  https://") && text.ends_with('…'), "{text}");
}

#[test]
fn ranked_search_and_selection_precede_shortcuts() {
    let mut vm = session("pill");
    eval(&mut vm, r#"(progn (setq romacs-pane-header-segments '(tab right-align
        (search :var hit :priority 90) (selection :var size :priority 75) header-line))
        (rename-buffer "*Help*")
        (setq-local mode-name "Help" hit "  1/7" size "  4L 200c"
          header-line-format (list (propertize "RET" 'face 'help-key-binding) " open · m mark · R rename · "
                                   (propertize "? keys" 'face 'help-key-binding 'romacs-pane-reserve t)))
        (split-window-right 55))"#);
    let text = shown(&mut vm);
    assert!(text.contains("1/7  4L 200c") && text.ends_with("? keys"), "{text}");
}

#[test]
fn a_key_face_does_not_make_cancel_the_menu() {
    let mut vm = session("pill");
    eval(&mut vm, r#"(progn (setq romacs-pane-header-segments '(tab right-align header-line))
        (rename-buffer "*vc-message*")
        (setq-local mode-name "Text"
          header-line-format (list (propertize "C-c C-c" 'face 'help-key-binding) " commit · "
                                   (propertize "C-c C-k" 'face 'help-key-binding) " cancel"))
        (split-window-right 40))"#);
    let text = shown(&mut vm);
    assert!(text.ends_with("C-c C-c commit"), "{text}");
}

#[test]
fn packages_keeps_its_actions_before_its_mode_label() {
    let mut vm = session("pill");
    eval(&mut vm, r#"(progn
        (setq romacs-pane-header-segments '(tab right-align (process :priority 40)
               (view-first :var primary :priority 45) (view-second :var secondary :priority 44)
               (view-third :var rest-keys :priority 43) (view-help :var menu :priority 50))
              romacs-pane-header--icons ["" "" "L" "" "" "" ""])
        (setq romacs-pane-header--icon-epoch (1+ (if (boundp 'romacs-pane-header--icon-epoch) romacs-pane-header--icon-epoch 0)))
        (rename-buffer "*Packages*")
        (setq-local mode-name "Package Menu" romacs-pane-header--mode-icon "P " buffer-read-only t
                    primary "  RET open ·" secondary " i mark ·" rest-keys " x execute · S sort ·" menu " ? keys"))"#);
    for (width, columns, actions) in [
        (430, 40, "RET open · ? keys"),
        (630, 60, "RET open · i mark · ? keys"),
        (830, 80, "RET open · i mark · x execute · S sort · ? keys"),
    ] {
        vm.set_frame_geometry(width, 876, 25, 10).unwrap();
        let header = vm.frame_snapshot(width, 876).unwrap().pane_headers.unwrap().headers.remove(0);
        assert_eq!(romacs_layout_input::band_columns(header.width, 10), columns);
        let text = header.text.utf8;
        assert!(text.contains("*Packages* L") && text.ends_with(actions), "{columns}: {text}");
        assert_eq!(text.contains("Package Menu"), columns == 80, "{columns}: {text}");
    }
    // The label and actions alone fill 79 columns. Even a low-ranked
    // process needs room before we can keep that label.
    eval(&mut vm, r#"(setq-local mode-line-process "busy" primary " RET open ·")"#);
    vm.set_frame_geometry(820, 876, 25, 10).unwrap();
    let header = vm.frame_snapshot(820, 876).unwrap().pane_headers.unwrap().headers.remove(0);
    assert_eq!(romacs_layout_input::band_columns(header.width, 10), 79);
    let text = header.text.utf8;
    assert!(!text.contains("Package Menu") && text.ends_with("busy RET open · i mark · x execute · S sort · ? keys"), "{text}");
}

#[test]
fn occur_recovers_the_mode_columns_for_its_name_at_seventy() {
    let mut vm = session("pill");
    eval(&mut vm, r#"(progn
        (setq romacs-pane-header-segments '(tab right-align header-line)
              romacs-pane-header--icons ["" "" "L" "" "" "" ""])
        (setq romacs-pane-header--icon-epoch (1+ (if (boundp 'romacs-pane-header--icon-epoch) romacs-pane-header--icon-epoch 0)))
        (rename-buffer "*Match: romacs-pane-header-name*")
        (setq-local mode-name "Occur" romacs-pane-header--mode-icon "O " buffer-read-only t
                    header-line-format (list "RET visit · e edit · n next · p previous · g refresh · "
                                             (propertize "? keys" 'romacs-pane-reserve t))))"#);
    vm.set_frame_geometry(730, 876, 25, 10).unwrap();
    let header = vm.frame_snapshot(730, 876).unwrap().pane_headers.unwrap().headers.remove(0);
    assert_eq!(romacs_layout_input::band_columns(header.width, 10), 70);
    let text = header.text.utf8;
    assert!(text.contains("O *Match: romacs-pane-header-name* L") && text.ends_with("RET visit · e edit · ? keys"), "{text}");
}

#[test]
fn occur_restores_its_wide_name_after_the_last_fit() {
    let mut vm = session("pill");
    vm.set_frame_geometry(980, 876, 25, 10).unwrap();
    eval(&mut vm, r#"(progn
        (setq romacs-pane-header-segments '(tab right-align (extra :var branch :priority 40) process header-line)
              romacs-pane-header--icons ["" "" "L" "" "" "" ""] romacs-pane-header-name-width 48)
        (setq romacs-pane-header--icon-epoch (1+ (if (boundp 'romacs-pane-header--icon-epoch) romacs-pane-header--icon-epoch 0)))
        (rename-buffer "*Match: a rather long search in 日記.el*")
        (setq-local mode-name "Occur" romacs-pane-header--mode-icon "O " buffer-read-only t
                    header-line-format (list "RET open · e edit · g refresh · " (propertize "? keys" 'romacs-pane-reserve t))))"#);
    let keys = "RET open · e edit · g refresh · ? keys";
    for (setup, suffix) in [
        ("(setq-local branch nil)", keys),
        (r#"(setq-local branch " long-branch")"#, keys),
        (r#"(setq-local branch nil mode-line-process "failed · 123 errors · 456 warnings · 789 notes"
                      header-line-format (list (propertize "? keys" 'romacs-pane-reserve t)))"#,
         "failed · 123 errors · 456 warnings  ? keys"),
    ] {
        eval(&mut vm, setup);
        let header = vm.frame_snapshot(980, 876).unwrap().pane_headers.unwrap().headers.remove(0);
        let text = &header.text.utf8;
        assert_eq!(romacs_layout_input::band_columns(header.width, 10), 95);
        assert!(text.contains("O *Match: a rather long search in 日記.el* L") && text.ends_with(suffix), "{text}");
        assert!(!text.contains("long-branch") && super::columns_of(text) <= 95, "{text}");
    }
}

#[test]
fn a_chat_name_stays_still_as_the_elapsed_time_gains_a_digit() {
    let mut vm = session("pill");
    vm.set_frame_geometry(930, 876, 25, 10).unwrap();
    eval(&mut vm, r#"(progn
        (setq romacs-pane-header-segments '(tab right-align header-line) romacs-pane-header-name-width 48)
        (rename-buffer "*agent: Review · completion card at the cursor, round 1 (Opus)*")
        (setq-local mode-name "Agent" romacs-pane-header--mode-icon ""))"#);
    let tabs = ["9s", "10s"].map(|elapsed| {
        eval(&mut vm, &format!(r#"(setq-local header-line-format "Model · high  auto  39%%  {elapsed} · C-c TAB stops")"#));
        let header = vm.frame_snapshot(930, 876).unwrap().pane_headers.unwrap().headers.remove(0);
        let tab = header.marks.segments.iter().find(|s| s.name == "tab").unwrap();
        assert!(header.text.utf8.contains(elapsed), "{}", header.text.utf8);
        header.text.utf8[tab.bytes.clone()].to_owned()
    });
    assert_eq!(tabs[0], tabs[1]);
}
