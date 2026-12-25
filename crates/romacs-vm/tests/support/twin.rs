//! A test that compares two VMs step by step runs as two processes at once,
//! itself and its twin: a process maps one world (`gnu_lisp.rs`), so a second
//! VM in it would boot from source. Both run the test's body; the twin says
//! what it shows at each step, and the test compares that with its own.
use std::io::{BufRead, BufReader, Read};
use std::process::{Child, ChildStdout, Command, Stdio};

const TWIN: &str = "ROMACS_TEST_TWIN";
/// Before each thing the twin says, on a line of its output.
const SAID: &str = "twin said: ";

/// The twin a test reads, or none in the twin itself.
pub struct Twin(Option<(Child, BufReader<ChildStdout>)>);

impl Twin {
    /// Whether this process is the twin.
    pub fn is_twin(&self) -> bool { self.0.is_none() }

    /// In the twin, say MINE; in the test, what its twin said at this step.
    pub fn said(&mut self, mine: &str) -> Option<String> {
        let Some((_, output)) = &mut self.0 else {
            println!("\n{SAID}{}", serde_json::json!(mine));
            return None;
        };
        let mut line = String::new();
        loop {
            line.clear();
            assert_ne!(output.read_line(&mut line).unwrap(), 0, "the twin ended before this step");
            if let Some(said) = line.strip_prefix(SAID) { return Some(serde_json::from_str(said).unwrap()); }
        }
    }

    /// MINE is what the twin has at this step.
    pub fn agrees(&mut self, mine: &str, context: &str) {
        if let Some(twins) = self.said(mine) { assert_eq!(mine, twins, "{context}"); }
    }

    /// The twin passed, and said nothing the test did not read.
    fn passed(&mut self) {
        let Some((child, output)) = &mut self.0 else { return };
        let mut rest = String::new();
        output.read_to_string(&mut rest).unwrap();
        assert!(child.wait().unwrap().success() && rest.contains("test result: ok. 1 passed;"), "the twin: {rest}");
        assert!(!rest.lines().any(|line| line.starts_with(SAID)), "the twin went on: {rest}");
    }
}

/// A failed test leaves no twin running.
impl Drop for Twin {
    fn drop(&mut self) {
        if let Some((child, _)) = &mut self.0 {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

/// Run BODY as the test TEST of the module MODULE (`module_path!()`) and as
/// its twin. A name that is no test's selects none: its twin says nothing.
pub fn twins(module: &str, test: &str, body: impl FnOnce(&mut Twin)) {
    let own = module.split_once("::").map_or_else(|| test.to_owned(), |(_crate, path)| format!("{path}::{test}"));
    let mut twin = Twin(if std::env::var(TWIN).is_ok_and(|twin| twin == own) { None } else {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", &own, "--nocapture"])
            .env(TWIN, &own)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let output = BufReader::new(child.stdout.take().unwrap());
        Some((child, output))
    });
    body(&mut twin);
    twin.passed();
}
