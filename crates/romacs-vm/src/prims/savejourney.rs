//! Native GNU fileio.c primitives reached by the real file-visiting journey.
use super::{Fault, Leaf, Next, Out, Step, Value};

defsubr! { name = "get-truename-buffer", gnu = "buffer.c:524", effect = Global,
fn get_truename_buffer(cx, filename: Value) {
    let field = cx.intern("buffer-file-truename");
    if let Some(found) = cx.indexed_truename(field, filename)? { return Ok(found); }
    let mut buffers = cx.lifecycle_list();
    while let Some((buffer, rest)) = cx.pair(buffers) {
        buffers = rest;
        if !cx.lifecycle_live_p(buffer) { continue; }
        let truename = cx.buffer_local_read(field, buffer)?;
        let Ok(actual) = cx.string_view(truename) else { continue; };
        // A symbol's name as `symbol-name' gives it, never its escaped key.
        if cx.with_text(filename, |name| (name.bytes, name.chars) == (&actual.bytes[..], actual.chars))? { return Ok(buffer); }
    }
    Ok(Value::NIL)
}}

fn file_mode_string(mode: u32) -> Vec<u8> {
    let mut out = b"----------".to_vec();
    // POSIX's S_IF* values, the same on Linux and macOS (whose libc types them u16).
    out[0] = match mode & 0o170_000 { 0o040_000 => b'd', 0o120_000 => b'l', 0o020_000 => b'c', 0o060_000 => b'b', 0o010_000 => b'p', 0o140_000 => b's', _ => b'-' };
    for (i, (mask, letter)) in [(0o400,b'r'),(0o200,b'w'),(0o100,b'x'),(0o040,b'r'),(0o020,b'w'),(0o010,b'x'),(0o004,b'r'),(0o002,b'w'),(0o001,b'x')].into_iter().enumerate() {
        if mode & mask != 0 { out[i + 1] = letter; }
    }
    for (index, mask, lower, upper) in [(3,0o4000,b's',b'S'),(6,0o2000,b's',b'S'),(9,0o1000,b't',b'T')] {
        if mode & mask != 0 { out[index] = if out[index] == b'x' { lower } else { upper }; }
    }
    out
}

defsubr! { name = "file-attributes", gnu = "dired.c:953", effect = Global,
fn file_attributes(cx, filename: Value; optional id_format: Value) -> Next {
    // dired.c:974: internal_condition_case_2 (Fexpand_file_name, FILENAME,
    // Qnil, Qt, Fidentity): any condition, a handler's among them, is the
    // value, and a value that is not a string answers nil.
    match super::expand_file_name::expand(cx, filename, Value::NIL) {
        Ok(Some(expanded)) => attributes_expanded(cx, expanded, &[id_format, filename]),
        Ok(None) => {
            let form = catching_expansion(cx, filename);
            Ok(Step::Call { f: cx.intern("eval"), args: vec![form, Value::TRUE], then: attributes_expanded, saved: vec![id_format, filename] })
        }
        Err(_) => Ok(Step::Done(Value::NIL)),
    }
}}

/// (condition-case err (expand-file-name 'NAME nil) (t err))
fn catching_expansion(cx: &mut Leaf<'_>, name: Value) -> Value {
    let quote = cx.intern("quote");
    let quoted = cx.list(&[quote, name]);
    let expand = cx.intern("expand-file-name");
    let call = cx.list(&[expand, quoted, Value::NIL]);
    let err = cx.intern("err");
    let catch_all = cx.list(&[Value::TRUE, err]);
    let condition_case = cx.intern("condition-case");
    cx.list(&[condition_case, err, call, catch_all])
}

fn attributes_expanded(cx: &mut Leaf<'_>, expanded: Value, saved: &[Value]) -> Next {
    if !matches!(cx.kind(expanded), crate::prim::leaf::Kind::String | crate::prim::leaf::Kind::Bytes) {
        return Ok(Step::Done(Value::NIL));
    }
    let id_format = saved[0];
    let path = cx.file_name_path(expanded)?;
    let operation = cx.intern("file-attributes");
    let handler = super::fileio::find_file_name_handler(cx, expanded, operation)?;
    if handler != Value::NIL {
        if cx.is_native_remote_handler(handler)? {
            return Ok(Step::Done(cx.remote_stat(expanded, false, id_format)?));
        }
        let mut args = vec![operation, expanded];
        if id_format != Value::NIL { args.push(id_format); }
        return Ok(Step::Call { f: handler, args, then: super::RETURNED, saved: vec![] });
    }
    let named = id_format != Value::NIL && id_format != cx.intern("integer");
    // A Dired listing's account tables answer only its exact 'string call.
    let tables = if cx.symbol_key(id_format) == Some("string") { cx.file_attribute_name_tables(saved[1]) } else { None };
    let resolve_now = named && tables.is_none();
    if cx.parks_file_io("file-attributes") {
        return super::directory::file_attributes(cx, path, resolve_now, tables);
    }
    attributes_read(cx, read_attributes(&path, resolve_now, &|| false), tables)
}

/// Decode a link target like any other file name, including raw bytes.
fn symlink_target(cx: &mut Leaf<'_>, path: &std::path::Path) -> Option<Value> {
    use std::os::unix::ffi::OsStrExt;
    let target = crate::host::read_link(path).ok()?;
    Some(cx.file_name_value(target.as_os_str().as_bytes()))
}

/// The host half of one entry. A named lookup can itself block on NSS.
pub(super) struct Attributes {
    metadata: std::fs::Metadata,
    link: Option<std::path::PathBuf>,
    user: Option<Vec<u8>>,
    group: Option<Vec<u8>>,
}

#[derive(Default)]
pub(super) struct ListingNames {
    users: rustc_hash::FxHashMap<u32, Option<String>>,
    groups: rustc_hash::FxHashMap<u32, Option<String>>,
}

/// PATH's row, not following a symlink; NAMES looks up both account names.
pub(super) fn read_attributes(path: &std::path::Path, names: bool, stop: &dyn Fn() -> bool) -> Option<Attributes> {
    let mut row = Attributes::read(path)?;
    if names { row.lookup_names(stop); }
    Some(row)
}

impl Attributes {
    pub(super) fn read(path: &std::path::Path) -> Option<Self> {
        let metadata = crate::host::symlink_metadata(path).ok()?;
        let link = if metadata.file_type().is_symlink() { Some(crate::host::read_link(path).ok()?) } else { None };
        Some(Self { metadata, link, user: None, group: None })
    }

    /// A single file may already have one name from the Lisp tables.
    pub(super) fn lookup_names(&mut self, stop: &dyn Fn() -> bool) {
        let _ = self.resolve(None, || if stop() { Err(()) } else { Ok(()) });
    }

    pub(super) fn resolve<E>(&mut self, names: Option<&mut ListingNames>, mut poll: impl FnMut() -> Result<(), E>) -> Result<(), E> {
        use std::os::unix::fs::MetadataExt;
        let (users, groups) = match names {
            Some(names) => (Some(&mut names.users), Some(&mut names.groups)),
            None => (None, None),
        };
        if self.user.is_none() { self.user = Leaf::identity_name(self.metadata.uid(), false, users, &mut poll)?; }
        if self.group.is_none() { self.group = Leaf::identity_name(self.metadata.gid(), true, groups, poll)?; }
        Ok(())
    }
}

/// Only the turn can consult Dired's tables. One job covers both misses,
/// carrying the original stat and any hit, with the tables on the turn.
pub(super) fn attributes_read(cx: &mut Leaf<'_>, entry: Option<Attributes>, tables: Option<(Value, Value)>) -> Next {
    use std::os::unix::fs::MetadataExt;
    let Some(mut row) = entry else { return Ok(Step::Done(Value::NIL)) };
    let mut save = None;
    if let Some((users, groups)) = tables {
        row.user = cx.cached_identity(row.metadata.uid(), users);
        row.group = cx.cached_identity(row.metadata.gid(), groups);
        if row.user.is_none() || row.group.is_none() {
            let users = if row.user.is_none() { users } else { Value::NIL };
            let groups = if row.group.is_none() { groups } else { Value::NIL };
            if cx.parks_file_io("account-names") {
                return super::directory::lookup_names(cx, row, [users, groups]);
            }
            row.lookup_names(&|| false);
            save = Some((users, groups));
        }
    }
    Ok(Step::Done(attribute_list(cx, Some(row), save)?))
}

/// ENTRY as `file-attributes` answers it, nil for no row. Only a table
/// that missed receives a name. An unresolved ID stays numeric.
pub(super) fn attribute_list(cx: &mut Leaf<'_>, entry: Option<Attributes>, tables: Option<(Value, Value)>) -> Out {
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::MetadataExt;
    let Some(Attributes { metadata, link, user, group }) = entry else { return Ok(Value::NIL) };
    let file_type = if metadata.file_type().is_dir() {
        Value::TRUE
    } else if let Some(target) = link {
        cx.file_name_value(target.as_os_str().as_bytes())
    } else {
        Value::NIL
    };
    let links = cx.bigint(metadata.nlink().into());
    let (users, groups) = tables.unwrap_or((Value::NIL, Value::NIL));
    let uid = cx.file_attribute_identity(metadata.uid(), user, users)?;
    let gid = cx.file_attribute_identity(metadata.gid(), group, groups)?;
    let atime = cx.lisp_time(super::time_value::nanos(metadata.atime(), metadata.atime_nsec()))?;
    let mtime = cx.lisp_time(super::time_value::nanos(metadata.mtime(), metadata.mtime_nsec()))?;
    let ctime = cx.lisp_time(super::time_value::nanos(metadata.ctime(), metadata.ctime_nsec()))?;
    let size = cx.bigint(metadata.size().into());
    let mode = cx.make_string(file_mode_string(metadata.mode()), false);
    let inode = cx.bigint(metadata.ino().into());
    let device = cx.bigint(metadata.dev().into());
    let mut list = Value::NIL;
    for value in [file_type, links, uid, gid, atime, mtime, ctime, size, mode, Value::TRUE, inode, device].into_iter().rev() { list = cx.cons(value, list); }
    Ok(list)
}

/// The call of FILENAME's handler for OPERATION, continuing in THEN, or None
/// when it has none. FILENAME must be a string.
fn handled(cx: &mut Leaf<'_>, operation: &str, filename: Value, then: super::Then) -> std::result::Result<Option<Step>, Fault> {
    let operation = cx.intern(operation);
    let handler = super::fileio::find_file_name_handler(cx, filename, operation)?;
    if handler == Value::NIL { return Ok(None); }
    Ok(Some(Step::Call { f: handler, args: vec![operation, filename], then, saved: vec![] }))
}

fn symlink_expanded(cx: &mut Leaf<'_>, filename: Value, _: &[Value]) -> Next {
    if let Some(call) = handled(cx, "file-symlink-p", filename, super::RETURNED)? { return Ok(call); }
    let path = cx.file_name_path(filename)?;
    Ok(Step::Done(symlink_target(cx, &path).unwrap_or(Value::NIL)))
}

defsubr! { name = "file-symlink-p", gnu = "fileio.c:3162", effect = Global,
fn file_symlink_p(cx, filename: Value) -> Next {
    if cx.string_view_from(filename, 0)?.bytes.contains(&0) {
        return Err(Fault::Wrong("filenamep", filename));
    }
    super::fileio::expanding(cx, filename, symlink_expanded, vec![])
}}

defsubr! { name = "file-name-nondirectory", gnu = "fileio.c:534", effect = Global,
fn file_name_nondirectory(cx, filename: Value) -> Next {
    if let Some(call) = handled(cx, "file-name-nondirectory", filename, directory_file_returned)? { return Ok(call); }
    let name = cx.string_view_from(filename, 0)?;
    let start = name.bytes.iter().rposition(|&b| b == b'/').map_or(0, |i| i + 1);
    let (bytes, multibyte) = (name.bytes[start..].to_vec(), name.multibyte);
    Ok(Step::Done(cx.make_string(bytes, multibyte)))
}}

defsubr! { name = "file-name-concat", gnu = "fileio.c:846", effect = Pure,
fn file_name_concat(cx, directory: Value; rest components) {
    // nil and "" are skipped; each part but the last gets a slash unless it
    // ends in one. Multibyte when any part is non-ASCII multibyte, a
    // unibyte non-ASCII part then converted as string-to-multibyte does.
    let mut parts = Vec::new();
    for &arg in std::iter::once(&directory).chain(components) {
        if arg == Value::NIL { continue; }
        let view = cx.string_view(arg).map_err(|_| Fault::Wrong("stringp", arg))?;
        if view.len() == 0 { continue; }
        parts.push((view.bytes().to_vec(), view.is_multibyte()));
    }
    let multibyte = parts.iter().any(|(bytes, multibyte)| *multibyte && !bytes.is_ascii());
    let mut out = Vec::new();
    let last = parts.len().saturating_sub(1);
    for (i, (bytes, part_multibyte)) in parts.into_iter().enumerate() {
        if multibyte && !part_multibyte {
            for b in bytes {
                let mut raw = [0; 5];
                let code = if b < 0x80 { u32::from(b) } else { crate::lstring::BYTE8_OFFSET + u32::from(b) };
                let n = crate::lstring::char_string(code, &mut raw);
                out.extend_from_slice(&raw[..n]);
            }
        } else {
            out.extend_from_slice(&bytes);
        }
        if i < last && out.last() != Some(&b'/') { out.push(b'/'); }
    }
    Ok(cx.make_string(out, multibyte))
}}

defsubr! { name = "file-name-as-directory", gnu = "fileio.c:634", effect = Global,
fn file_name_as_directory(cx, file: Value) -> Next {
    if let Some(call) = handled(cx, "file-name-as-directory", file, directory_file_returned)? { return Ok(call); }
    let crate::lstring::OwnedStr { mut bytes, multibyte, .. } = cx.string_view(file)?;
    if bytes.is_empty() { bytes.extend_from_slice(b"./"); }
    else if bytes.last() != Some(&b'/') { bytes.push(b'/'); }
    Ok(Step::Done(cx.make_string(bytes, multibyte)))
}}

fn directory_file_returned(cx: &mut Leaf<'_>, value: Value, _: &[Value]) -> Next {
    if cx.is_readable_string(value) { Ok(Step::Done(value)) }
    else { Err(Fault::Error("Invalid handler in ‘file-name-handler-alist’".into())) }
}

defsubr! { name = "directory-file-name", gnu = "fileio.c:727", effect = Global,
fn directory_file_name(cx, directory: Value) -> Next {
    if let Some(call) = handled(cx, "directory-file-name", directory, directory_file_returned)? { return Ok(call); }
    let crate::lstring::OwnedStr { mut bytes, multibyte, .. } = cx.string_view(directory)?;
    if !(bytes.len() == 2 && bytes[0] == b'/') {
        while bytes.len() > 1 && bytes.last() == Some(&b'/') { bytes.pop(); }
    }
    Ok(Step::Done(cx.make_string(bytes, multibyte)))
}}

const DIRECTORY_RETURNED: super::Then = |cx, value, _| {
    Ok(Step::Done(if cx.is_readable_string(value) { value } else { Value::NIL }))
};

defsubr! { name = "file-name-directory", gnu = "fileio.c:509", effect = Global,
fn file_name_directory(cx, filename: Value) -> Next {
    if let Some(call) = handled(cx, "file-name-directory", filename, DIRECTORY_RETURNED)? { return Ok(call); }
    let name = cx.string_view_from(filename, 0)?;
    let Some(end) = name.bytes.iter().rposition(|&b| b == b'/') else { return Ok(Step::Done(Value::NIL)) };
    let (bytes, multibyte) = (name.bytes[..=end].to_vec(), name.multibyte);
    Ok(Step::Done(cx.make_string(bytes, multibyte)))
}}

/// A unibyte non-ASCII NAME is an encoded file name (`ENCODE_FILE`'s output,
/// which `set-auto-coding-function` receives). Romacs file names are UTF-8, so
/// its bytes name the same file as the multibyte string they spell.
fn decoded_name(cx: &mut Leaf<'_>, name: Value) -> std::result::Result<Value, Fault> {
    let view = cx.string_view(name)?;
    if view.is_multibyte() || view.bytes().is_ascii() { return Ok(name); }
    let bytes = view.bytes().to_vec();
    super::filename::utf8_file_names(cx, "file-name-case-insensitive-p")?;
    // DECODE_FILE: bytes that are not UTF-8 are raw-byte characters.
    Ok(cx.file_name_value(&bytes))
}

defsubr! { name = "file-name-case-insensitive-p", gnu = "fileio.c:2688", effect = Global,
fn file_name_case_insensitive_p(cx, filename: Value) -> Next {
    let filename = decoded_name(cx, filename)?;
    super::fileio::expanding(cx, filename, case_expanded, vec![])
}}

fn case_expanded(cx: &mut Leaf<'_>, expanded: Value, _: &[Value]) -> Next {
    if let Some(call) = handled(cx, "file-name-case-insensitive-p", expanded, super::RETURNED)? { return Ok(call); }
    let path = cx.file_name_path(expanded)?;
    Ok(Step::Done(Value::from_bool(folds_case(&path))))
}

// Deliberately differs from pinned GNU, whose GNU/Linux answer is nil by
// platform assumption (fileio.c `file_name_case_insensitive_err'): the
// filesystem is measured, by its type and its directory's casefold flag. No
// directory is listed, so its size cannot matter, and every failure answers
// GNU's nil.
#[cfg(target_os = "linux")]
fn folds_case(path: &std::path::Path) -> bool {
    let Some(directory) = containing_directory(path) else { return false };
    classify_case(crate::host::filesystem_type(&directory).ok(), || crate::host::directory_flags(&directory))
}

// macOS asks the filesystem, as GNU does there (fileio.c, DARWIN_OS).
#[cfg(target_os = "macos")]
fn folds_case(path: &std::path::Path) -> bool {
    containing_directory(path).is_some_and(|directory| crate::host::case_sensitive(&directory).is_ok_and(|sensitive| !sensitive))
}

/// PATH when it is a directory, else the directory its name is in: the
/// nearest that exists, as GNU's walk up the tree finds on trouble.
fn containing_directory(mut path: &std::path::Path) -> Option<std::path::PathBuf> {
    loop {
        match crate::host::entry_type(path) {
            Ok(t) if std::fs::FileType::is_dir(&t) => return Some(path.to_owned()),
            Ok(_) => return path.parent().map(std::path::Path::to_owned),
            Err(_) => path = path.parent()?,
        }
    }
}

/// Linux's answer: by the filesystem's type, and for some types by the
/// directory's casefold flag.
#[cfg(target_os = "linux")]
mod case_magic {
    // Filesystem magic numbers (statfs(2); linux/magic.h, else the driver).
    pub(super) const MSDOS_SUPER_MAGIC: u32 = 0x4d44; // vfat and msdos
    pub(super) const EXFAT_SUPER_MAGIC: u32 = 0x2011_bab0;
    pub(super) const NTFS_SB_MAGIC: u32 = 0x5346_544e; // fs/ntfs, case-insensitive unless case_sensitive=yes
    pub(super) const HFS_SUPER_MAGIC: u32 = 0x4244;
    pub(super) const HFSPLUS_SUPER_MAGIC: u32 = 0x482b;
    pub(super) const EXT4_SUPER_MAGIC: u32 = 0xef53; // ext2, ext3 and ext4
    pub(super) const F2FS_SUPER_MAGIC: u32 = 0xf2f5_2010;
    pub(super) const TMPFS_MAGIC: u32 = 0x0102_1994; // casefold since Linux 6.13
    /// linux/fs.h: "case-insensitive name lookup" on this directory.
    pub(super) const FS_CASEFOLD_FL: u32 = 0x4000_0000;

    /// Whether a filesystem of type `FS_TYPE` folds case: by its type, or, where
    /// folding is a per-directory attribute, by the directory's FLAGS, asked
    /// only there. Any error answers nil, as GNU does when it cannot tell.
    pub(super) fn classify_case(fs_type: Option<u32>, flags: impl FnOnce() -> std::io::Result<u32>) -> bool {
        match fs_type {
            Some(MSDOS_SUPER_MAGIC | EXFAT_SUPER_MAGIC | NTFS_SB_MAGIC | HFS_SUPER_MAGIC | HFSPLUS_SUPER_MAGIC) => true,
            Some(EXT4_SUPER_MAGIC | F2FS_SUPER_MAGIC | TMPFS_MAGIC) => flags().is_ok_and(|f| f & FS_CASEFOLD_FL != 0),
            _ => false,
        }
    }
}
#[cfg(target_os = "linux")]
use case_magic::classify_case;

#[cfg(all(test, target_os = "linux"))]
mod case_tests {
    use super::case_magic::{
        EXFAT_SUPER_MAGIC, EXT4_SUPER_MAGIC, F2FS_SUPER_MAGIC, FS_CASEFOLD_FL, HFS_SUPER_MAGIC,
        HFSPLUS_SUPER_MAGIC, MSDOS_SUPER_MAGIC, NTFS_SB_MAGIC, TMPFS_MAGIC, classify_case,
    };
    fn error(errno: i32) -> std::io::Result<u32> { Err(std::io::Error::from_raw_os_error(errno)) }
    fn unasked() -> std::io::Result<u32> { panic!("flags asked of a filesystem without casefold") }

    #[test]
    fn a_folding_filesystem_type_answers_t_without_flags() {
        for magic in [MSDOS_SUPER_MAGIC, EXFAT_SUPER_MAGIC, NTFS_SB_MAGIC, HFS_SUPER_MAGIC, HFSPLUS_SUPER_MAGIC] {
            assert!(classify_case(Some(magic), unasked), "{magic:#x}");
        }
    }

    #[test]
    fn other_filesystem_types_answer_nil_without_flags() {
        // btrfs, xfs, ntfs3 (case-sensitive unless mounted nocase), CIFS,
        // SMB2 (the server and mount options decide), FUSE.
        for magic in [0x9123_683e, 0x5846_5342, 0x7366_746e, 0xff53_4d42, 0xfe53_4d42, 0x6573_5546] {
            assert!(!classify_case(Some(magic), unasked), "{magic:#x}");
        }
    }

    #[test]
    fn a_casefold_capable_filesystem_answers_from_the_directory_flag() {
        for magic in [EXT4_SUPER_MAGIC, F2FS_SUPER_MAGIC, TMPFS_MAGIC] {
            assert!(classify_case(Some(magic), || Ok(FS_CASEFOLD_FL | 0x80000)), "{magic:#x}");
            assert!(!classify_case(Some(magic), || Ok(0x80000)), "{magic:#x}");
            for errno in [libc::ENOTTY, libc::EPERM, libc::EACCES, libc::ELOOP] {
                assert!(!classify_case(Some(magic), || error(errno)), "{magic:#x} {errno}");
            }
        }
    }

    #[test]
    fn a_statfs_error_answers_nil() {
        for errno in [libc::EACCES, libc::ENOENT, libc::ENOSYS] {
            assert!(!classify_case(error(errno).ok(), unasked), "{errno}");
        }
    }
}

#[cfg(test)]
mod listing_tests {
    use super::super::directory::wait_tests::{corpus, text, vm};
    use crate::host::{Since, as_evaluator, take_blocked_by};

    fn nss_calls(vm: &mut crate::Vm, form: &str) -> [u64; 2] {
        let calls = as_evaluator(None, || {
            let _ = take_blocked_by(Since::Take);
            if let Err(error) = vm.eval_source(form) { panic!("{form}: {error}"); }
            take_blocked_by(Since::Take)
        });
        ["getpwuid", "getgrgid"].map(|api| calls.iter().filter(|t| t.api == api).map(|t| t.calls).sum())
    }

    /// Exercise both cache outcomes even on a host with no account for the build user.
    #[test]
    fn cached_names_are_private_to_each_row_and_absences_stay_numeric() -> std::io::Result<()> {
        use std::os::unix::fs::MetadataExt;
        let dir = tempfile::tempdir()?;
        let metadata = dir.path().metadata()?;
        let (uid, gid) = (metadata.uid(), metadata.gid());
        let mut vm = vm();
        let mut cx = super::Leaf::new(&mut vm);
        let mut row = |names: &mut super::ListingNames| {
            let mut entry = super::Attributes::read(dir.path()).expect("fixture directory");
            entry.resolve(Some(names), || Err("unexpected NSS lookup")).expect("cached IDs");
            let attrs = super::attribute_list(&mut cx, Some(entry), None).ok().expect("attributes");
            let fields = cx.list_elements(attrs).ok().expect("attribute list");
            [fields[2], fields[3]]
        };
        let mut names = super::ListingNames::default();
        names.users.insert(uid, None);
        names.groups.insert(gid, None);
        assert_eq!(row(&mut names), [uid, gid].map(super::Value::expect_fixnum));
        names.users.insert(uid, Some("alice".into()));
        names.groups.insert(gid, Some("staff".into()));
        let first = row(&mut names);
        let second = row(&mut names);
        for (i, expected) in ["alice", "staff"].into_iter().enumerate() {
            assert!(cx.fill_string(first[i], u32::from(b'x')).is_ok());
            assert_eq!(cx.string_text(second[i]).ok().as_deref(), Some(expected));
        }
        Ok(())
    }

    #[test]
    fn directory_names_are_looked_up_once_per_listing_and_copied_per_row() -> std::io::Result<()> {
        let tmp = tempfile::tempdir()?;
        let path = tmp.path().join("listing");
        let mut vm = vm();
        text(&mut vm, &format!("(setq dir {})", corpus(&path)));
        std::os::unix::fs::symlink("a", path.join("link"))?;
        let plain = r#"(setq files (directory-files dir t "^[^.]" t 3))"#;
        let numeric = r#"(setq rows (directory-files-and-attributes dir t "^[^.]" t 'integer 3))"#;
        let named = r#"(setq rows (directory-files-and-attributes dir t "^[^.]" nil 'string))"#;
        assert_eq!(nss_calls(&mut vm, plain), [0, 0]);
        assert_eq!(nss_calls(&mut vm, numeric), [0, 0]);
        assert_eq!(text(&mut vm, "(list (length rows) (equal files (mapcar 'car rows)))"), "(3 t)");
        // A single account can need several NSS calls as its buffer grows.
        let baseline = nss_calls(&mut vm, r#"(file-attributes (concat dir "/a") 'string)"#);
        assert!(baseline.into_iter().all(|calls| calls >= 1));
        for _ in 0..2 {
            // Reading a link can advance its atime. The listing stats it before readlink.
            use std::os::unix::fs::MetadataExt;
            let link = std::fs::symlink_metadata(path.join("link"))?;
            let atime = super::super::time_value::nanos(link.atime(), link.atime_nsec());
            text(&mut vm, &format!("(setq current-time-list nil link-atime '({atime} . 1000000000))"));
            assert_eq!(nss_calls(&mut vm, named), baseline);
            assert_eq!(text(&mut vm, r#"(let ((expected (mapcar (lambda (f) (cons f (file-attributes f 'string)))
                                                       (directory-files dir t "^[^.]"))))
                (setcar (nthcdr 5 (assoc (concat dir "/link") expected)) link-atime)
                (or (equal rows expected)
                    (mapcar (lambda (r) (list (cdr r) (cdr (assoc (car r) expected)))) rows)))"#), "t");
            assert_eq!(text(&mut vm, "(mapcar (lambda (i)
                (let ((a (nth i (car rows))) (b (nth i (car (cdr rows)))))
                  (if (and (stringp a) (> (length a) 0))
                      (let ((original (copy-sequence b)))
                        (aset a 0 (if (= (aref a 0) 88) 89 88))
                        (and (not (equal a b)) (equal b original)))
                    (equal a b)))) '(3 4))"), "(t t)");
        }
        Ok(())
    }
}
