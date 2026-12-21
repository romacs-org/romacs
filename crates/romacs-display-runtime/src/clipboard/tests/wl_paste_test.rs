//! The wl-paste fallback, driven through a `sh -c` stand-in that answers as
//! wl-paste would; `$1`.. are the arguments the fallback passes.

use super::*;

fn stand_in(script: &str) -> WlPaste {
    WlPaste::with_command(["sh", "-c", script, "wl-paste"])
}

fn soon() -> Instant {
    Instant::now() + Duration::from_secs(5)
}

const PNG_OWNER: &str = r#"
case "$*" in
  --list-types) printf 'text/html\nimage/png\n' ;;
  "--no-newline --type image/png") printf '\211PNG\0\n' ;;
  *) exit 7 ;;
esac"#;

#[test]
fn offers_name_legacy_text_targets_as_mime() {
    let paste = stand_in(r"printf 'TARGETS\nimage/png\nUTF8_STRING\nTEXT\nSTRING\ntext/plain\n\n'");
    assert_eq!(
        paste.offer(soon()).unwrap().into_mimes(),
        ["image/png", "text/plain;charset=utf-8", "text/plain"]
    );
}

#[test]
fn no_owner_is_an_empty_offer_and_no_image() {
    let paste = stand_in("echo 'Nothing is copied' >&2; exit 1");
    assert_eq!(paste.offer(soon()).unwrap(), ClipboardOffer::default());
    let request = ImageRequest::new("image/png", 1024).unwrap();
    assert_eq!(
        paste.read_image(&request, soon()).unwrap(),
        ImageRead::NotOffered
    );
}

#[test]
fn image_bytes_are_the_owners_own() {
    let request = ImageRequest::new("image/png", 1024).unwrap();
    assert_eq!(
        stand_in(PNG_OWNER).read_image(&request, soon()).unwrap(),
        ImageRead::Image {
            mime: "image/png".to_owned(),
            bytes: b"\x89PNG\0\n".to_vec()
        }
    );
}

#[test]
fn an_image_is_asked_for_in_the_owners_spelling() {
    let paste = stand_in(
        r#"case "$*" in
  --list-types) printf 'Image/PNG\n' ;;
  "--no-newline --type Image/PNG") printf 'ok' ;;
  *) exit 7 ;;
esac"#,
    );
    let request = ImageRequest::new("image/png", 1024).unwrap();
    assert_eq!(
        paste.read_image(&request, soon()).unwrap(),
        ImageRead::Image {
            mime: "Image/PNG".to_owned(),
            bytes: b"ok".to_vec()
        }
    );
}

#[test]
fn an_unoffered_type_is_never_read() {
    let request = ImageRequest::new("image/jpeg", 1024).unwrap();
    assert_eq!(
        stand_in(PNG_OWNER).read_image(&request, soon()).unwrap(),
        ImageRead::NotOffered
    );
}

#[test]
fn an_oversized_image_stops_at_the_limit_without_waiting_for_the_owner() {
    let paste = stand_in(
        r#"case "$1" in
  --list-types) printf 'image/png\n' ;;
  *) exec cat /dev/zero ;;
esac"#,
    );
    let request = ImageRequest::new("image/png", 16).unwrap();
    let started = Instant::now();
    assert_eq!(
        paste.read_image(&request, soon()).unwrap(),
        ImageRead::TooLarge { limit: 16 }
    );
    assert!(started.elapsed() < Duration::from_secs(2));
}

#[test]
fn a_stalled_owner_fails_at_the_deadline() {
    let paste = stand_in(
        r#"case "$1" in
  --list-types) printf 'image/png\n' ;;
  *) exec sleep 30 ;;
esac"#,
    );
    let request = ImageRequest::new("image/png", 1024).unwrap();
    let started = Instant::now();
    let result = paste.read_image(&request, started + Duration::from_millis(200));
    assert_eq!(result, Err("clipboard transfer timed out".to_owned()));
    assert!(started.elapsed() < Duration::from_secs(2));
}

#[test]
fn a_missing_program_is_an_error_not_an_empty_offer() {
    let paste = WlPaste::with_command(["/nonexistent/romacs-wl-paste"]);
    let err = paste.offer(soon()).unwrap_err();
    assert!(err.starts_with("wl-paste:"), "{err}");
}

#[test]
fn a_killed_wl_paste_is_an_error_not_an_empty_offer() {
    let err = stand_in("kill -KILL $$").offer(soon()).unwrap_err();
    assert!(err.starts_with("wl-paste:"), "{err}");
}
