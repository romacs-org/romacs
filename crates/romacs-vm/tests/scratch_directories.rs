//! Where `support/disk_tempdir.rs` puts a test's scratch directory: never in
//! the checkout, and in the user's cache whatever `XDG_CACHE_HOME` holds.
#[path = "support/disk_tempdir.rs"]
mod disk_tempdir;
use disk_tempdir::{disk_tempdir, fresh_outside, user_cache};
use std::path::{Path, PathBuf};

/// `missing/..` cannot be resolved until `missing` is made, and names the
/// checkout from then on.
#[test]
fn a_base_that_leads_into_the_checkout_once_made_is_refused() {
    let temp = disk_tempdir("scratch-parent-");
    let checkout = temp.path().join("checkout");
    std::fs::create_dir(&checkout).unwrap();
    let base = temp.path().join("missing/../checkout");
    let made = fresh_outside(&checkout, &base, "scratch-");
    assert!(made.is_none(), "{made:?}");
    assert_eq!(std::fs::read_dir(&checkout).unwrap().count(), 0, "scratch in the checkout");
    assert!(!temp.path().join("missing").exists(), "a refused base was made");
    assert!(fresh_outside(&checkout, &temp.path().join("beside"), "scratch-").is_some());
}

#[test]
fn an_unusable_xdg_cache_home_leaves_the_cache_in_home() {
    let cache = |xdg: &str, home: &str| user_cache(Some(xdg.into()), Some(home.into()));
    let in_home = Some(PathBuf::from("/home/u/.cache"));
    for xdg in ["", "rel/cache", "/var/../cache"] {
        assert_eq!(cache(xdg, "/home/u"), in_home, "{xdg:?}");
    }
    assert_eq!(user_cache(None, Some("/home/u".into())), in_home);
    assert_eq!(cache("/var/cache", "/home/u").as_deref(), Some(Path::new("/var/cache")));
    assert_eq!(cache("", "rel/home"), None);
}
