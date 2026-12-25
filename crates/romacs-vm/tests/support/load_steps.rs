//! How far a load report (`Vm::load_report`) says one file loaded, told by the
//! forms themselves: a form added to the file or taken from it moves no answer.
use serde_json::Value;

/// The steps of the file whose path ends in SUFFIX, one for each top-level
/// form it read, in order.
fn file_steps<'r>(report: &'r Value, suffix: &str) -> Vec<&'r Value> {
    let steps: Vec<_> = report["steps"].as_array().unwrap().iter()
        .filter(|step| step["file"].as_str().unwrap().ends_with(suffix)).collect();
    assert!(!steps.is_empty(), "{suffix}: read no form");
    for (index, step) in steps.iter().enumerate() {
        assert_eq!(step["ordinal"], index + 1, "{suffix}: skipped a form or read one twice: {step}");
    }
    steps
}

/// Whether no line after STEP's form opens another top-level form in its file.
fn is_last_form(step: &Value) -> bool {
    let source = std::fs::read(step["file"].as_str().unwrap()).unwrap();
    let form = usize::try_from(step["byte"].as_u64().unwrap()).unwrap();
    !source[form..].windows(2).any(|pair| pair == b"\n(")
}

/// The file whose path ends in SUFFIX ran every form it has, to its last one.
/// Answers its steps.
pub fn assert_file_completed<'r>(report: &'r Value, suffix: &str) -> Vec<&'r Value> {
    let steps = file_steps(report, suffix);
    for step in &steps {
        assert_eq!(step["status"], "ok", "{suffix}: {step}");
    }
    let last = steps[steps.len() - 1];
    assert!(is_last_form(last), "{suffix}: stopped before its end, after {last}");
    steps
}

/// The file whose path ends in SUFFIX ran every form up to the one that opens
/// with HEAD, which signalled an error ending in ERROR and was the last it
/// read. Answers that step.
pub fn assert_file_stopped_at<'r>(report: &'r Value, suffix: &str, head: &str, error: &str) -> &'r Value {
    let steps = file_steps(report, suffix);
    let failed = steps[steps.len() - 1];
    for step in &steps[..steps.len() - 1] {
        assert_eq!(step["status"], "ok", "{suffix}: stopped before {head}: {step}");
    }
    assert_eq!(failed["status"], "error", "{suffix}: never stopped at {head}: {failed}");
    assert!(failed["source"].as_str().unwrap().starts_with(head), "{suffix}: stopped at another form than {head}: {failed}");
    assert!(failed["error"].as_str().unwrap().ends_with(error), "{suffix}: stopped for another reason than {error}: {failed}");
    failed
}
