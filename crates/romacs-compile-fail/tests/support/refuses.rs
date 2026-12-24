//! Programs the compiler must refuse, each for its recorded reason. A test
//! mounts this with
//! `#[path = "../../romacs-compile-fail/tests/support/refuses.rs"] mod refuses;`.
use std::fs;
use std::path::Path;
use std::sync::Mutex;

#[path = "compiler.rs"]
mod compiler;
use compiler::{WORKSPACE, compiler};

/// Programs checked at a time.
const THREADS: usize = 4;

/// Require the compiler to refuse every program of DIRECTORIES (relative to
/// the package) with exactly the diagnostics recorded in its `.stderr`.
///
/// # Panics
///
/// Naming each program that compiles or is refused otherwise.
pub fn refuses(directories: &[&str]) {
    let programs = Mutex::new(directories.iter().flat_map(|directory| programs(directory)).collect::<Vec<_>>());
    let failures = Mutex::new(Vec::new());
    std::thread::scope(|scope| {
        for _ in 0..THREADS {
            scope.spawn(|| {
                loop {
                    let Some(program) = programs.lock().unwrap().pop() else { break };
                    if let Err(failure) = refused_as_recorded(&program) {
                        failures.lock().unwrap().push(format!("{program}: {failure}"));
                    }
                }
            });
        }
    });
    let failures = failures.into_inner().unwrap();
    assert!(failures.is_empty(), "{} not refused as recorded:\n\n{}", failures.len(), failures.join("\n\n"));
}

/// This package's directory as rustc names it.
fn package() -> &'static str {
    let relative = Path::new(env!("CARGO_MANIFEST_DIR")).strip_prefix(WORKSPACE).expect("a package of the workspace");
    relative.to_str().expect("a UTF-8 path")
}

/// The programs of DIRECTORY, relative to the package.
fn programs(directory: &str) -> Vec<String> {
    let entries = fs::read_dir(Path::new(env!("CARGO_MANIFEST_DIR")).join(directory)).unwrap_or_else(|error| panic!("{directory}: {error}"));
    let paths = entries.map(|entry| entry.unwrap().path()).filter(|path| path.extension().is_some_and(|kind| kind == "rs"));
    let programs: Vec<_> = paths.map(|path| format!("{directory}/{}", path.file_name().unwrap().display())).collect();
    assert!(!programs.is_empty(), "{directory} holds no program");
    programs
}

fn refused_as_recorded(program: &str) -> Result<(), String> {
    let output = compiler()
        .args(["--crate-type=bin", "--diagnostic-width=140", "-Adead_code"])
        .arg(format!("{}/{program}", package()))
        .output()
        .expect("run rustc");
    let said = portable(&String::from_utf8_lossy(&output.stderr), program);
    if output.status.success() {
        return Err(format!("compiled\n{said}"));
    }
    let record = Path::new(env!("CARGO_MANIFEST_DIR")).join(program).with_extension("stderr");
    let recorded = fs::read_to_string(&record).map_err(|error| format!("{}: {error}; rustc said\n{said}", record.display()))?;
    if said.lines().map(even_gutter).eq(recorded.lines().map(even_gutter)) {
        return Ok(());
    }
    Err(format!("refused otherwise than recorded\n--- recorded\n{recorded}--- rustc\n{said}"))
}

/// STDERR as it reads on any checkout and after any edit of the libraries:
/// paths from the package, `$WORKSPACE` or `$RUST`, line numbers in PROGRAM
/// alone, and no closing summary.
fn portable(stderr: &str, program: &str) -> String {
    let mut lines: Vec<String> = Vec::new();
    let mut elsewhere = false;
    for line in stderr.lines().filter(|line| !is_summary(line)) {
        let start = line.trim_start();
        if start.starts_with("--> ") || start.starts_with("::: ") {
            let (arrow, place) = start.split_at(4);
            let place = portable_path(place);
            elsewhere = !place.starts_with(program);
            let numbers = |c: char| elsewhere && (c == ':' || c.is_ascii_digit());
            lines.push(format!(" {arrow}{}", place.trim_end_matches(numbers)));
            continue;
        }
        elsewhere &= start.starts_with(|c: char| c == '|' || c == '.' || c.is_ascii_digit());
        let line = if elsewhere { start.trim_start_matches(|c: char| c.is_ascii_digit()) } else { line };
        let line = line.trim_end().replace(&format!("{}/", package()), "$DIR/");
        let others = start.strip_prefix("and ").and_then(|rest| rest.strip_suffix(" others"));
        let counted = others.is_some_and(|count| count.parse::<u32>().is_ok());
        lines.push(if counted { "and $N others".to_owned() } else { line });
    }
    lines.join("\n").trim_end().to_owned() + "\n"
}

/// rustc's last lines, which count the errors and name their codes.
fn is_summary(line: &str) -> bool {
    ["error: aborting due to ", "For more information about ", "Some errors have detailed explanations: "]
        .iter()
        .any(|summary| line.starts_with(summary))
}

/// PLACE (`PATH:LINE:COLUMN`) from this package, the workspace or Rust's own
/// sources, the one absolute path: Cargo names the others from the workspace.
fn portable_path(place: &str) -> String {
    if let Some(own) = place.strip_prefix(package()).and_then(|rest| rest.strip_prefix('/')) {
        return own.to_owned();
    }
    match place.split_once("/library/") {
        Some((_, rust)) if place.starts_with('/') => format!("$RUST/{rust}"),
        _ => format!("$WORKSPACE/{place}"),
    }
}

/// LINE with one space around the line number that leads it: the widest
/// number of a diagnostic sets the margin of all its lines.
fn even_gutter(line: &str) -> (&str, &str) {
    let line = line.trim_start();
    let number = line.find(|c: char| !c.is_ascii_digit()).unwrap_or(line.len());
    let (number, text) = line.split_at(number);
    (number, text.trim_start())
}
