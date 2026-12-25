//! The recording oracle is the pin, or nothing is recorded (R228).
//!
//! `tools/lib/gnu_oracle.py`, through which a recorder chooses its GNU,
//! refuses an unset, relative or non-pin oracle, judged by what the binary
//! itself reports: the pin is `mirror_commit` in
//! `ledger/parity-reference.toml`.
use std::path::PathBuf;
use std::process::{Command, Output};

fn repo() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .unwrap()
}

/// `mirror_commit` from ledger/parity-reference.toml: the one declared GNU pin.
fn pin() -> String {
    let text = std::fs::read_to_string(repo().join("ledger/parity-reference.toml")).unwrap();
    let line = text
        .lines()
        .find(|l| l.starts_with("mirror_commit"))
        .expect("ledger/parity-reference.toml declares mirror_commit");
    let commit = line.split('"').nth(1).unwrap().to_owned();
    assert_eq!(
        commit.len(),
        40,
        "mirror_commit is a full revision: {commit}"
    );
    commit
}

// ---- the recorder's refusal, against fake oracles that report a revision ----

struct Fake(PathBuf);

impl Fake {
    fn new(name: &str, revision: &str) -> Fake {
        let dir = std::env::temp_dir().join(format!("gnu-oracle-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let bin = dir.join("emacs");
        std::fs::write(
            &bin,
            format!(
                "#!/bin/sh\nprintf '{{\"revision\":\"{revision}\",\"version\":\"32.0.50\"}}'\n"
            ),
        )
        .unwrap();
        let mut perm = std::fs::metadata(&bin).unwrap().permissions();
        std::os::unix::fs::PermissionsExt::set_mode(&mut perm, 0o755);
        std::fs::set_permissions(&bin, perm).unwrap();
        Fake(bin)
    }
}

fn oracle(value: Option<&str>) -> Output {
    let mut cmd = Command::new("python3");
    cmd.arg(repo().join("tools/lib/gnu_oracle.py"))
        .arg("check")
        .env_remove("ROMACS_GNU_ORACLE");
    if let Some(v) = value {
        cmd.env("ROMACS_GNU_ORACLE", v);
    }
    cmd.output().expect("python3 runs tools/lib/gnu_oracle.py")
}

fn text(out: &Output) -> String {
    format!(
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    )
}

#[test]
fn the_recorder_refuses_an_oracle_that_reports_another_revision() {
    let old = Fake::new("old", "b28750b822dc45ffdceda3ea44a3c8b93f4e5a6b");
    let out = oracle(Some(old.0.to_str().unwrap()));
    assert!(
        !out.status.success() && text(&out).contains("REFUSED") && text(&out).contains(&pin()),
        "a non-pin oracle must be refused, naming the pin:\n{}",
        text(&out)
    );
}

#[test]
fn the_recorder_accepts_an_oracle_that_reports_the_pin() {
    let good = Fake::new("pin", &pin());
    let out = oracle(Some(good.0.to_str().unwrap()));
    assert!(
        out.status.success(),
        "the pin must be accepted:\n{}",
        text(&out)
    );
    assert!(
        text(&out).contains(&format!("\"revision\": \"{}\"", pin())),
        "{}",
        text(&out)
    );
}

#[test]
fn the_recorder_refuses_without_an_explicit_absolute_oracle() {
    // Unset: no default and no PATH lookup, even though PATH has an emacs.
    let unset = oracle(None);
    assert!(
        !unset.status.success() && text(&unset).contains("ROMACS_GNU_ORACLE is unset"),
        "an unset oracle must be refused:\n{}",
        text(&unset)
    );
    let relative = oracle(Some("emacs"));
    assert!(
        !relative.status.success() && text(&relative).contains("not an absolute path"),
        "a PATH-relative oracle must be refused:\n{}",
        text(&relative)
    );
}
