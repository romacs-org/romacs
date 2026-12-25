//! How far a load report (`Vm::load_report`) says one file loaded, told by the
//! forms themselves: a form added to the file or taken from it moves no answer.
use romacs_vm::Vm;
use serde_json::Value;

/// Where TEXT's first form opens, past blanks and comments, told without the
/// reader: a form the reader and the loader both skip opens here all the same.
fn opening(text: &str) -> usize {
    let mut rest = text;
    loop {
        rest = rest.trim_start_matches(['\t', '\n', '\x0b', '\x0c', '\r', ' ']);
        let Some(comment) = rest.strip_prefix(';') else { return text.len() - rest.len() };
        rest = comment.split_once('\n').map_or("", |(_, after)| after);
    }
}

/// STEPS are the first forms of TEXT, each in its place. Answers how many forms
/// TEXT has. READ tells where the first form of a text ends, None without one.
pub fn assert_first_forms(steps: &[&Value], text: &str, suffix: &str, mut read: impl FnMut(&str) -> Option<usize>) -> usize {
    let (mut forms, mut at) = (Vec::new(), 0);
    while let Some(end) = read(&text[at..]) {
        let open = opening(&text[at..]);
        assert!(open < end, "{suffix}: the form read at {at} ends before it opens");
        forms.push(at + open);
        at += end;
    }
    assert_eq!(at + opening(&text[at..]), text.len(), "{suffix}: a form after the last one read, at {at}");
    for (index, step) in steps.iter().enumerate() {
        assert!(step["ordinal"] == index + 1 && forms.get(index).is_some_and(|byte| step["byte"] == *byte),
            "{suffix}: skipped a form or read one twice: {step}, form {} opens at {:?}", index + 1, forms.get(index));
    }
    forms.len()
}

/// The steps of the one file whose path ends in SUFFIX, its first forms each in
/// its place, and how many forms the file has.
fn file_steps<'r>(report: &'r Value, suffix: &str) -> (Vec<&'r Value>, usize) {
    let steps: Vec<_> = report["steps"].as_array().unwrap().iter()
        .filter(|step| step["file"].as_str().unwrap().ends_with(suffix)).collect();
    let file = &steps.first().unwrap_or_else(|| panic!("{suffix}: read no form"))["file"];
    assert!(steps.iter().all(|step| step["file"] == *file), "{suffix}: names more than one file");
    let text = std::fs::read_to_string(file.as_str().unwrap()).unwrap();
    let mut vm = Vm::new();
    let forms = assert_first_forms(&steps, &text, suffix, |rest| vm.read_source(rest).unwrap().map(|(_, end)| end));
    (steps, forms)
}

/// The file whose path ends in SUFFIX ran every form it has, to its last one.
/// Answers its steps.
pub fn assert_file_completed<'r>(report: &'r Value, suffix: &str) -> Vec<&'r Value> {
    let (steps, forms) = file_steps(report, suffix);
    for step in &steps {
        assert_eq!(step["status"], "ok", "{suffix}: {step}");
    }
    assert_eq!(steps.len(), forms, "{suffix}: stopped before its end, after {}", steps[steps.len() - 1]);
    steps
}

/// The file whose path ends in SUFFIX ran every form up to the one that opens
/// with HEAD, which signalled an error ending in ERROR and was the last it
/// read. Answers that step.
pub fn assert_file_stopped_at<'r>(report: &'r Value, suffix: &str, head: &str, error: &str) -> &'r Value {
    let (steps, _) = file_steps(report, suffix);
    let failed = steps[steps.len() - 1];
    for step in &steps[..steps.len() - 1] {
        assert_eq!(step["status"], "ok", "{suffix}: stopped before {head}: {step}");
    }
    assert_eq!(failed["status"], "error", "{suffix}: never stopped at {head}: {failed}");
    assert!(failed["source"].as_str().unwrap().starts_with(head), "{suffix}: stopped at another form than {head}: {failed}");
    assert!(failed["error"].as_str().unwrap().ends_with(error), "{suffix}: stopped for another reason than {error}: {failed}");
    failed
}
