//! The compiler that built this test, as a command that finds what the test
//! links (src/lib.rs). `refuses.rs` checks whole programs with it.
use std::path::Path;
use std::process::Command;

/// The rustc command that compiled this test.
const COMMAND: &[&str] = romacs_compile_fail::command!();
/// Where Cargo runs rustc, so where the libraries' relative source paths start.
pub const WORKSPACE: &str = env!("ROMACS_WORKSPACE_DIR");

/// This test's compiler, naming what the test links: its edition, features
/// and every library Cargo gave it.
///
/// Cargo builds those libraries into the directory of the test's executable.
/// They are looked for beside the executable that runs, so one carried off
/// with its target directory finds its own copies, not the original's. (With
/// `--target` Cargo keeps procedural macros elsewhere, and those stay put.)
///
/// # Panics
///
/// When one of the libraries is gone.
pub fn compiler() -> Command {
    let (rustc, args) = COMMAND.split_first().expect("the compiler's path");
    let executable = std::env::current_exe().expect("this test's path");
    let here = executable.parent().expect("its directory").to_str().expect("a UTF-8 path");
    let built_in = args.iter().skip_while(|arg| **arg != "--out-dir").nth(1).expect("Cargo names an output directory");
    let mut command = Command::new(rustc);
    command.current_dir(WORKSPACE).args(args.iter().filter(|arg| arg.starts_with("--edition=")));
    for pair in args.windows(2).filter(|pair| matches!(pair[0], "--extern" | "-L" | "--cfg" | "--target")) {
        let value = pair[1].replace(built_in, here);
        if let ("--extern", Some((name, library))) = (pair[0], value.split_once('=')) {
            assert!(Path::new(library).is_file(), "{name} is not where this test was linked with it: {library}");
        }
        command.arg(pair[0]).arg(value);
    }
    command.args(["--emit=metadata", "--out-dir", env!("CARGO_TARGET_TMPDIR"), "--color=never"]);
    command
}
