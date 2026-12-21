use super::{Leaf, Next, Step, Value, acl_errno, acl_errno_valid, errno, host};

/// Darwin `file-acl`'s answer for PATH, ABSNAME's: its extended ACL in
/// `acl_to_text`'s form (`acl_get_file`, `ACL_TYPE_EXTENDED`), nil when it
/// has none.
pub(super) fn access_acl(cx: &mut Leaf<'_>, path: &std::path::Path, absname: Value) -> Next {
    // The names come from the membership service, which can wait on a
    // directory server.
    match host::extended_acl_text(path) {
        Ok(Some(text)) => Ok(Step::Done(cx.string(&String::from_utf8_lossy(&text)))),
        Ok(None) => Ok(Step::Done(Value::NIL)),
        Err(e) => acl_errno(cx, "Getting ACLs", absname, &e),
    }
}

/// Darwin `set-file-acl` of PATH, ABSNAME's, to ACL-STRING: its bytes up
/// to a NUL, as GNU passes SSDATA, read by `acl_from_text` and set by
/// `acl_set_file`. An errno `acl_errno_valid` rejects answers nil.
pub(super) fn set_access_acl(cx: &mut Leaf<'_>, path: &std::path::Path, absname: Value, acl_string: Value) -> Next {
    let bytes = cx.string_bytes(acl_string)?;
    let prefix = bytes.split(|&b| b == 0).next().unwrap_or_default();
    let text = std::ffi::CString::new(prefix)
        .map_err(|e| errno(cx, "Converting ACL", &[absname], &std::io::Error::from(e)))?;
    let acl = match host::Acl::from_text(&text) {
        Ok(acl) => acl,
        Err(e) if acl_errno_valid(&e) => return Err(errno(cx, "Converting ACL", &[absname], &e)),
        Err(_) => return Ok(Step::Done(Value::NIL)),
    };
    match host::set_extended_acl(path, &acl) {
        Ok(()) => Ok(Step::Done(Value::TRUE)),
        Err(e) if !acl_errno_valid(&e) => Ok(Step::Done(Value::NIL)),
        Err(e) => Err(errno(cx, "Setting ACL", &[absname], &e)),
    }
}
