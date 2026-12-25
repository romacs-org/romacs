//! Which folded target holds a test file, by its source: shared by the build
//! script and its unit tests.
//! Keep in sync with `tools/lib/test_modules.py`.

pub fn includes(source: &str, path: &str) -> bool {
    source.contains(&format!("#[path = \"{path}\"]"))
        || source.contains(&format!("include!(\"{path}\")"))
}

/// The folded target of a test file's SOURCE, SUPPORT being the helpers that
/// boot GNU's Lisp. An executable has one allocator, so a file that counts
/// allocations is in `counting` even when it boots that Lisp.
pub fn target(source: &str, support: &[String]) -> &'static str {
    if source.contains("use crate::counting_alloc::") {
        "counting"
    } else if support.iter().any(|file| includes(source, file)) {
        "gnu"
    } else {
        "all"
    }
}

/// Follow sibling includes backwards, visiting each reachable helper once.
pub fn support(files: &[(String, String)]) -> Vec<String> {
    let mut found = vec!["gnu_lisp.rs"];
    let mut index = 0;
    while index < found.len() {
        for (name, source) in files {
            if !found.contains(&name.as_str()) && includes(source, found[index]) {
                found.push(name);
            }
        }
        index += 1;
    }
    found
        .into_iter()
        .map(|name| format!("support/{name}"))
        .collect()
}

#[test]
fn a_file_that_counts_and_boots_gnu_lisp_is_in_counting() {
    let support = [String::from("support/gnu_lisp.rs")];
    let boots = "#[path = \"support/gnu_lisp.rs\"]\nmod gnu_lisp;\n";
    let counts = "use crate::counting_alloc::measure;\n";
    assert_eq!(target(&format!("{boots}{counts}"), &support), "counting");
    assert_eq!(target(counts, &support), "counting");
    assert_eq!(target(boots, &support), "gnu");
    assert_eq!(target("", &support), "all");
}

#[test]
fn a_cycle_needs_a_path_to_gnu_lisp() {
    let mut files = [
        ("helper.rs".into(), String::from("#[path = \"next.rs\"]")),
        ("next.rs".into(), String::from("include!(\"helper.rs\");")),
    ];
    assert_eq!(support(&files), ["support/gnu_lisp.rs"]);
    files[0].1.push_str("\n#[path = \"gnu_lisp.rs\"]");
    assert_eq!(
        support(&files),
        [
            "support/gnu_lisp.rs",
            "support/helper.rs",
            "support/next.rs"
        ]
    );
}
