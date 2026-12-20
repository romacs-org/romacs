//! GNU boot classification shared by the build script and its unit test.
//! Keep in sync with `tools/lib/test_modules.py`.

pub fn includes(source: &str, path: &str) -> bool {
    source.contains(&format!("#[path = \"{path}\"]"))
        || source.contains(&format!("include!(\"{path}\")"))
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
