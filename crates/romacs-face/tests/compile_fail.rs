//! Face data cannot be built or changed around its checks.
#[path = "../../romacs-compile-fail/tests/support/refuses.rs"]
mod refuses;

#[test]
fn face_data_is_checked_and_immutable() {
    refuses::refuses(&["tests/ui"]);
}
