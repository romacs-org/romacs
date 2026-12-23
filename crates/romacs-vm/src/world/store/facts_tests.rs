use super::*;
use super::super::{World, private_store};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

/// A library `load-path` searches twenty names for in each directory.
fn names() -> impl Iterator<Item = String> { (0..20).map(|i| format!("lib{i}.el")) }

/// A fresh tree for test NAME: `early` and `late` on a load-path, `shut`,
/// one with no other record, `link` and `alias` to `late`, and no `none` nor
/// `gone`. Only `link` is asked where it leads.
fn tree(name: &str) -> PathBuf {
    let root = std::env::temp_dir().canonicalize().unwrap().join(format!("romacs-facts-{}-{name}", std::process::id()));
    remove(&root);
    for dir in ["early", "late", "other", "shut"] { std::fs::create_dir_all(root.join(dir)).unwrap(); }
    std::fs::write(root.join("late/found.el"), "(one)").unwrap();
    std::fs::write(root.join("other/found.el"), "(one)").unwrap();
    for link in ["link", "alias"] { symlink(root.join("late"), root.join(link)).unwrap(); }
    root
}

fn remove(root: &Path) {
    let _ = std::fs::set_permissions(root.join("shut"), std::fs::Permissions::from_mode(0o700));
    let _ = std::fs::remove_dir_all(root);
}

/// What a build that searches the tree at ROOT records, by the recorder.
fn trace(root: &Path) -> Json {
    host::enter_build(host::Pinned { clock: SystemTime::UNIX_EPOCH, pid: 1, seed: [0; 4] });
    for dir in ["early", "late", "shut", "none", "link", "alias"] {
        for name in names() { host::probe(host::Probe::IsFile, root.join(dir).join(name)); }
    }
    host::probe(host::Probe::IsFile, root.join("early/found.el"));
    host::probe(host::Probe::IsFile, root.join("late/found.el"));
    host::probe(host::Probe::IsDir, root.join("gone"));
    host::probe(host::Probe::IsDir, root.join("early"));
    host::probe(host::Probe::IsFile, root.join("early").join(std::ffi::OsStr::from_bytes(b"\xff.el")));
    host::read_file(root.join("late/found.el")).unwrap();
    host::canonicalize(root.join("link")).unwrap();
    host::read_dir(root.join("other")).unwrap().for_each(drop);
    // A build asks most of them again, elsewhere: the recorder keeps both.
    let mut trace = host::leave_build().unwrap();
    let mut again = trace["records"].as_array().unwrap().clone();
    for record in &mut again { record["site"] = json!({"file": "again.el", "line": 1}); }
    trace["records"].as_array_mut().unwrap().extend(again);
    trace
}

/// The rule before facts were kept once and by directory, the oracle here:
/// every record is asked again, alone.
fn each_record_holds(trace: &Json) -> bool {
    trace["records"].as_array().unwrap().iter().filter(|record| host::keyed(record)).all(|record| {
        let mut expected = record.clone();
        expected.as_object_mut().unwrap().remove("site");
        host::replay(record).is_some_and(|now| host::same_fact(&expected, &now))
    })
}

/// WORLD's verdict once its manifest is published from TRACE.
fn publish(root: &Path, trace: &Json) -> World {
    let store = root.join("store");
    private_store(&store).unwrap();
    let world = World { store, key: [0x4f; 32], recipe: vec![] };
    let manifest = world.manifest(trace, &json!([]), json!({}));
    world.publish(".json", manifest.to_string().as_bytes()).unwrap();
    world
}

/// What changes, whether the world still holds, and the change.
type Change<'a> = (&'a str, bool, &'a dyn Fn(&Path));

/// After each change of the host, the manifest's verdict is that of every
/// record asked again alone, and the one named here.
#[test]
fn a_manifest_is_as_stale_as_its_records_asked_one_by_one() {
    let write = |path: PathBuf| std::fs::write(path, "").unwrap();
    let mode = |path: PathBuf, mode: u32| std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    let crowd = |dir: PathBuf| (0..500).for_each(|i| std::fs::write(dir.join(format!("crowd{i}")), "").unwrap());
    let retarget = |r: &Path, link: &str, to: &str| { std::fs::remove_file(r.join(link)).unwrap(); symlink(r.join(to), r.join(link)).unwrap(); };
    let changes: &[Change] = &[
        ("nothing", true, &|_| {}),
        ("a file read changed", false, &|r| std::fs::write(r.join("late/found.el"), "(changed)").unwrap()),
        ("a file read changed, its size and mtime kept", false, &|r| {
            let file = r.join("late/found.el");
            let modified = std::fs::metadata(&file).unwrap().modified().unwrap();
            std::fs::write(&file, "(two)").unwrap();
            std::fs::File::options().write(true).open(&file).unwrap().set_modified(modified).unwrap();
        }),
        ("a file read removed", false, &|r| std::fs::remove_file(r.join("late/found.el")).unwrap()),
        ("an absent file made", false, &|r| write(r.join("late/lib3.el"))),
        ("a file made that shadows one found later", false, &|r| write(r.join("early/found.el"))),
        ("one made in a directory that lists alone", false, &|r| write(r.join("shut/lib9.el"))),
        ("one made among many files", false, &|r| { crowd(r.join("shut")); write(r.join("shut/lib9.el")); }),
        ("many other files made", true, &|r| crowd(r.join("shut"))),
        ("a directory of an absent file's name", true, &|r| std::fs::create_dir(r.join("shut/lib3.el")).unwrap()),
        ("a dangling symlink of its name", true, &|r| symlink("nowhere", r.join("shut/lib3.el")).unwrap()),
        ("a symlink of its name to a file", false, &|r| symlink("../other/found.el", r.join("shut/lib3.el")).unwrap()),
        ("a name that differs in case", true, &|r| write(r.join("shut/LIB3.el"))),
        ("a name not UTF-8", true, &|r| write(r.join("shut").join(std::ffi::OsStr::from_bytes(b"\xfe.el")))),
        ("one made beside a name not UTF-8", false, &|r| {
            write(r.join("shut").join(std::ffi::OsStr::from_bytes(b"\xfe.el")));
            write(r.join("shut/lib3.el"));
        }),
        ("an absent name not UTF-8 made", false, &|r| write(r.join("early").join(std::ffi::OsStr::from_bytes(b"\xff.el")))),
        ("a directory made where none was", false, &|r| std::fs::create_dir(r.join("gone")).unwrap()),
        ("a searched directory made, empty", true, &|r| std::fs::create_dir(r.join("none")).unwrap()),
        ("a searched directory made, with a file", false, &|r| { std::fs::create_dir(r.join("none")).unwrap(); write(r.join("none/lib0.el")); }),
        ("a directory removed", false, &|r| std::fs::remove_dir_all(r.join("early")).unwrap()),
        ("a searched directory removed", true, &|r| std::fs::remove_dir_all(r.join("shut")).unwrap()),
        ("a listed directory made unreadable", false, &|r| mode(r.join("other"), 0o300)),
        ("a searched directory made unreadable", true, &|r| mode(r.join("shut"), 0o300)),
        ("one made in a directory made unreadable", false, &|r| { write(r.join("shut/lib3.el")); mode(r.join("shut"), 0o300); }),
        ("one made in a directory not searchable", true, &|r| { write(r.join("shut/lib3.el")); mode(r.join("shut"), 0o600); }),
        ("a symlink's target changed", false, &|r| retarget(r, "link", "other")),
        ("a searched symlink led to a directory with a file", false, &|r| {
            std::fs::create_dir(r.join("fresh")).unwrap();
            write(r.join("fresh/lib3.el"));
            retarget(r, "alias", "fresh");
        }),
        ("a searched symlink led to one without", true, &|r| retarget(r, "alias", "other")),
        ("a searched directory made a file", true, &|r| { std::fs::remove_dir(r.join("shut")).unwrap(); write(r.join("shut")); }),
        ("a listed directory's entry made", false, &|r| write(r.join("other/new.el"))),
    ];
    for (i, (what, holds, change)) in changes.iter().enumerate() {
        let root = tree(&format!("change-{i}"));
        let trace = trace(&root);
        let world = publish(&root, &trace);
        change(&root);
        let (then, now) = (each_record_holds(&trace), world.checked_manifest(true, None, true));
        assert_eq!((then, now.is_ok()), (*holds, *holds), "{what}: {now:?}");
        assert!(*holds || now.as_ref().is_err_and(|why| why.get("stale").is_some()), "{what}: {now:?}");
        remove(&root);
    }
}

/// Each directory is listed as it is asked, so a file made after one check
/// stales the next; the names it cannot answer for stay records.
#[test]
fn a_manifest_keeps_each_fact_once_and_no_listing() {
    let root = tree("once");
    let trace = trace(&root);
    let world = publish(&root, &trace);
    let manifest = world.checked_manifest(true, None, true).unwrap();
    let absent = manifest["absent"].as_object().unwrap();
    assert_eq!(absent.len(), 6, "{absent:?}");
    assert_eq!(absent[root.join("early").to_str().unwrap()].as_array().unwrap().len(), 21, "each name once");
    let records = manifest["records"].as_array().unwrap();
    assert!(records.iter().all(|r| r.get("site").is_none()));
    let once: HashSet<String> = records.iter().map(Json::to_string).collect();
    assert_eq!(once.len(), records.len(), "a record twice");
    assert!(records.iter().any(|r| r["path"].get("hex").is_some()), "a name no listing answers for");
    std::fs::write(root.join("shut/lib5.el"), "").unwrap();
    let why = world.checked_manifest(true, None, true).unwrap_err();
    assert_eq!((&why["stale"]["result"], &why["now"]["result"]), (&json!(false), &json!(true)), "{why}");
    assert_eq!(why["now"]["path"], json!(root.join("shut/lib5.el")));
    remove(&root);
}

/// A file made during the build is recorded absent and then present: both
/// facts are kept, so no state of the host satisfies them.
#[test]
fn facts_of_one_path_that_disagree_never_hold() {
    let root = tree("disagree");
    let file = root.join("shut/lib3.el");
    let mut trace = trace(&root);
    trace["records"].as_array_mut().unwrap().push(json!({"kind": "probe", "probe": "IsFile", "path": file, "result": true}));
    let world = publish(&root, &trace);
    for present in [false, true] {
        if present { std::fs::write(&file, "").unwrap(); }
        assert!(!each_record_holds(&trace));
        let why = world.checked_manifest(true, None, true).unwrap_err();
        assert_eq!((&why["stale"]["path"], &why["stale"]["result"]), (&json!(file), &json!(!present)), "{why}");
    }
    remove(&root);
}

/// A manifest of another format, or one whose absent files cannot be read,
/// is no world, though every record it has holds. An installed launch, which
/// asks only the identity records, refuses another format too.
#[test]
fn a_manifest_of_another_format_is_no_world() {
    let root = tree("format");
    let world = publish(&root, &trace(&root));
    let sound = world.checked_manifest(true, None, true).unwrap();
    let why = |field: &str, value: Json, all: bool| {
        let mut other = sound.clone();
        other[field] = value;
        world.publish(".json", other.to_string().as_bytes()).unwrap();
        world.checked_manifest(all, None, all).unwrap_err()
    };
    for all in [true, false] {
        assert_eq!(why("format", json!("romacs-world 3"), all), json!({"format": "romacs-world 3"}));
        assert_eq!(why("format", Json::Null, all), json!({"format": null}));
    }
    assert!(why("absent", Json::Null, true).get("manifest").is_some());
    remove(&root);
}

/// Probes answer where a listing would cost more or could miss a name that
/// opens a file: few names, many entries, a name that is not ASCII. One
/// that differs in case is asked for, as a file system may fold it.
#[test]
fn a_listing_answers_only_where_it_is_cheaper_and_sure() {
    let root = tree("listing");
    let dir = root.join("shut");
    let listed = |names| listing(dir.to_str().unwrap(), names);
    (0..32).for_each(|i| std::fs::write(dir.join(format!("LIB{i}.el")), "").unwrap());
    assert!(listed(15).is_none(), "few names");
    let names = listed(16).unwrap();
    assert!(may_exist("lib3.el", &names) && may_exist("Lib3.EL", &names) && !may_exist("lib32.el", &names));
    std::fs::write(dir.join("one-more"), "").unwrap();
    assert!(listed(16).is_none() && listed(17).is_some(), "past two entries a name");
    // Names that differ only in case are entries read all the same.
    let cased = |bits: usize| "abcdef".char_indices().map(|(i, c)| if bits >> i & 1 == 1 { c.to_ascii_uppercase() } else { c }).collect::<String>();
    (0..32).for_each(|bits| std::fs::write(root.join("early").join(cased(bits)), "").unwrap());
    let early = |names| listing(root.join("early").to_str().unwrap(), names);
    assert_eq!(early(16).unwrap().len(), 1);
    std::fs::write(root.join("early").join(cased(32)), "").unwrap();
    assert!(early(16).is_none(), "past two entries a name, in one case");
    // The Kelvin sign folds to `k'.
    std::fs::write(dir.join("\u{212a}.el"), "").unwrap();
    assert!(listed(100).is_none());
    let fact = |path: &str| json!({"kind": "probe", "probe": "IsFile", "path": path, "result": false});
    for alias in ["/d/LIB~1.EL", "/d/a.el.", "/d/a.el ", "/d/", "a.el", "/a.el", "/d/\u{212a}.el"] {
        assert_eq!(absent_file(&fact(alias)), None, "{alias}");
    }
    assert_eq!(absent_file(&fact("/d/c++-mode.el")), Some(("/d", "c++-mode.el")));
    remove(&root);
}
