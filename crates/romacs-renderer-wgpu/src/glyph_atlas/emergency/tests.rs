use super::*;

use std::sync::Arc;

fn standalone_spleen_sfnt() -> Vec<u8> {
    let path = romacs_test_fonts::spleen_2_2_0().woff();
    read_outline_source(&path.to_string_lossy(), 0).expect("decode").bytes.as_ref().clone()
}

#[test]
fn priming_a_file_adds_its_faces_once() {
    let mut db = fontdb::Database::new();
    let original = db.load_font_source(fontdb::Source::Binary(Arc::new(standalone_spleen_sfnt())))[0];
    let mut fonts = EmergencyFonts::with(FontSystem::new_with_locale_and_db("en-US".into(), db));
    let attrs = Attrs::new();
    let before = fonts.font_system.get_font_matches(&attrs);
    let path = romacs_test_fonts::spleen_2_2_0().woff();
    let path = path.to_string_lossy();

    assert!(fonts.prime_file(&path));
    let after = fonts.font_system.get_font_matches(&attrs);
    assert!(!Arc::ptr_eq(&before, &after), "matching must see the primed face");
    assert_eq!(after.len(), before.len() + 1);
    assert!(fonts.font_system.db().face(original).is_some());
    assert!(fonts.prime_file(&path), "a primed file stays primed");
    assert!(Arc::ptr_eq(&after, &fonts.font_system.get_font_matches(&attrs)), "and is loaded once");
}

#[test]
fn a_file_that_does_not_load_leaves_matching_alone() {
    let mut db = fontdb::Database::new();
    db.load_font_source(fontdb::Source::Binary(Arc::new(standalone_spleen_sfnt())));
    let mut fonts = EmergencyFonts::with(FontSystem::new_with_locale_and_db("en-US".into(), db));
    let attrs = Attrs::new();
    let before = fonts.font_system.get_font_matches(&attrs);
    assert!(!fonts.prime_file(""));
    assert!(Arc::ptr_eq(&before, &fonts.font_system.get_font_matches(&attrs)));
}
