//! Drive a loadup file (lisp/session/romacs-loadup-bootstrap.el, the chain
//! GNU's `lisp/loadup.el` runs, in its order) form by form, and report what
//! each of its load sites did.
//!
//! GNU's dump runs `temacs -l loadup`: every top-level form in order, each
//! `(load "FILE")` call loading FILE the way `readevalloop` does. This module
//! runs the file's own forms the same way, with one deviation: **a failed load
//! site does not end the run.** GNU's dump aborts at the first error. Here
//! each `(load ...)` call written in the file is rewritten to
//! `(romacs-loadup--load SITE ...)`, which calls the real `load` and, if it
//! signals anything other than a `file-error`, records the failure and returns
//! nil, so the NEXT load site still runs. `file-error` is re-signalled because
//! the file's own handler for it must still see it. Likewise a top-level form
//! that signals is recorded and the next top-level form runs. Inside each
//! loaded file, loading is GNU's: the file stops at its first form that
//! signals, so a file is COMPLETE only if `load` returned normally.
//!
//! Load sites are found in the file's text by [`load_sites`]: an open paren,
//! the symbol `load`, then whitespace, outside strings, comments and character
//! literals. Their number and names are cross-checked against GNU's own reader
//! by evidence/loadup/gnu-probe/sites.el.
//!
//! [`installed_load_path`] is GNU's `load-path` when `ROMACS_LISP_DIR` names
//! GNU's original tree: ledger/divergences VM2-LP1.
use romacs_vm::Vm;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

mod forms;
mod report;
use forms::scan_forms;
pub use report::Report as Loadup;
use report::one_line;

/// One `(load ...)` call written in loadup.el, in source order.
#[derive(Clone, Debug, PartialEq, romacs_snapshot::Snapshot)]
pub struct Site {
    /// 1-based, source order: the Nth `(load ...)` call in loadup.el's source order.
    pub index: usize,
    /// The literal file argument, e.g. `"byte-run"`.
    pub name: String,
    /// 1-based line in loadup.el.
    pub line: usize,
    /// 0-based top-level loadup form that contains it.
    pub form: usize,
    /// Byte offset of the `(` in loadup.el.
    pub byte: usize,
}

/// What became of one load site.
#[derive(Clone, Debug, PartialEq, romacs_snapshot::Snapshot)]
pub enum Outcome {
    /// `load` returned normally: all `forms` top-level forms evaluated.
    Complete { forms: usize },
    /// `load` signalled at form `failed` (1-based); `forms` before it evaluated.
    Partial { forms: usize, failed: usize, line: usize, source: String, error: String, total: Total },
    /// `load` with NOERROR found no file (GNU returns nil the same way).
    Absent,
    /// `load` signalled `file-missing` before reading a form: the file is not
    /// in this tree (GNU generates some of these at build time).
    Missing { error: String },
    /// The site was never called. `why` names the loadup form's outcome.
    NotReached { why: String },
}

/// How many top-level forms the file has, by Romacs's own reader.
#[derive(Clone, Debug, PartialEq, romacs_snapshot::Snapshot)]
pub enum Total {
    Forms(usize),
    /// The reader stopped at this 1-based form; the file has at least that many.
    ReaderStopped { at: usize, error: String },
}

pub type Span = (usize, usize, usize);
/// A file loaded (by `require` or `load`) while a site ran: forms evaluated, first failing `line N form K: error`.
pub type Nested = (String, usize, Option<String>);

#[derive(Clone, Debug, romacs_snapshot::Snapshot)]
pub struct Row {
    pub site: Site,
    pub outcome: Outcome,
    /// The files other than its own loaded while this site ran, in order.
    pub nested: Vec<Nested>,
}

/// A top-level loadup.el form that signalled (it is not a load site's own
/// failure: those are caught in the wrapper).
#[derive(Clone, Debug, romacs_snapshot::Snapshot)]
pub struct FormFailure {
    pub form: usize,
    pub line: usize,
    pub source: String,
    pub error: String,
}

/// Top-level form spans of `source` and the load sites inside them.
///
/// # Errors
/// Returns an error for unbalanced lists, a top-level atom or string,
/// or a load site whose file name is not a literal string.
pub fn load_sites(source: &str) -> Result<(Vec<Span>, Vec<Site>), String> {
    scan_forms(source, true)
}

/// Read top-level form spans `(start, end, line)` without interpreting nested load calls.
///
/// # Errors
/// Returns an error for unbalanced lists or a top-level atom or string.
pub fn form_spans(source: &str) -> Result<Vec<Span>, String> {
    scan_forms(source, false).map(|(spans, _)| spans)
}

/// The wrapper every rewritten load site calls. Plain functions only, defined
/// before GNU's byte-run.el replaces `defun`. Each site appends one entry to
/// `romacs-loadup--log`: (SITE . ok), (SITE . absent) or (SITE error DATA).
const WRAPPER: &str = r#"
(setq romacs-loadup--log nil)
(defun romacs-loadup--load (site file &optional noerror nomessage nosuffix must-suffix)
  (condition-case romacs-loadup--error
      (if (load file noerror nomessage nosuffix must-suffix)
          (progn (setq romacs-loadup--log (cons (cons site 'ok) romacs-loadup--log)) t)
        (setq romacs-loadup--log (cons (cons site 'absent) romacs-loadup--log))
        nil)
    (error
     (setq romacs-loadup--log
           (cons (cons site (cons 'error romacs-loadup--error)) romacs-loadup--log))
     (if (memq (car romacs-loadup--error) '(file-error file-missing))
         (signal (car romacs-loadup--error) (cdr romacs-loadup--error)))
     nil)))
"#;

/// Rewrite every load site of `form_text` (which starts at `offset` in
/// loadup.el) to call the wrapper with its site index.
fn rewrite(form_text: &str, offset: usize, sites: &[Site]) -> String {
    let mut out = String::with_capacity(form_text.len() + 64);
    let mut at = 0;
    for site in sites {
        let local = site.byte - offset;
        out.push_str(&form_text[at..local]);
        let _ = write!(out, "(romacs-loadup--load {}", site.index);
        at = local + "(load".len();
    }
    out.push_str(&form_text[at..]);
    out
}

/// GNU's installed `load-path` for the Lisp directory `dir`: for GNU's
/// original tree (`lisp_layout::gnu_original`), `(DIR)` grown by
/// `normal-top-level`'s subdirs loop ([`apply_subdirs`]), as a dumped GNU
/// Emacs starts with it; none for a runtime tree, whose layout declares
/// every directory (`lisp_layout::own_load_path`).
///
/// # Errors
/// Returns an error when the root cannot be resolved or an entry has
/// subdirectories outside the domain reproduced by [`apply_subdirs`].
pub fn installed_load_path(dir: &Path) -> Result<Vec<PathBuf>, String> {
    let dir = dir.canonicalize().map_err(|e| format!("GNU lisp directory {}: {e}", dir.display()))?;
    if !crate::lisp_layout::gnu_original(&dir) { return Ok(vec![]); }
    let (path, _, skipped) = apply_subdirs(vec![dir.to_string_lossy().into_owned()], &dir);
    if let Some((entry, why)) = skipped.first() { return Err(format!("subdirs.el of {entry}: {why}")); }
    Ok(path.into_iter().map(PathBuf::from).collect())
}

/// Run `bootstrap` (lisp/session/romacs-loadup-bootstrap.el, the chain the batch
/// package runner preloads) on `load_path`, as that runner does.
///
/// # Errors
/// Fails if the load path or prelude cannot be installed, the file cannot be
/// read or scanned, or the VM cannot run the wrapper or report its log.
pub fn drive_bootstrap(vm: &mut Vm, bootstrap: &Path, load_path: &[PathBuf]) -> Result<Loadup, String> {
    let begun = std::time::Instant::now();
    vm.set_load_path(load_path)?;
    let mut loadup = run_recorded(vm, bootstrap, load_path)?;
    loadup.load_path_len = load_path.len();
    loadup.seconds = begun.elapsed().as_secs_f64();
    Ok(loadup)
}

/// `run`, with the loader's steps its report reads recorded for the run
/// only: the session after it keeps no record of them.
fn run_recorded(vm: &mut Vm, file: &Path, search: &[PathBuf]) -> Result<Loadup, String> {
    let recording = vm.recording_load_steps();
    vm.record_load_steps(true);
    let loadup = run(vm, file, search);
    vm.record_load_steps(recording);
    loadup
}

/// Every top-level form of `file` in order, its load sites through the
/// wrapper; each site's file is found on `search` as `load` finds it.
fn run(vm: &mut Vm, file: &Path, search: &[PathBuf]) -> Result<Loadup, String> {
    // Through the host boundary, so a world build records the file it ran.
    let loadup = romacs_vm::host::canonicalize(file).map_err(|e| format!("{}: {e}", file.display()))?;
    let source = romacs_vm::host::read_to_string(&loadup).map_err(|e| format!("{}: {e}", loadup.display()))?;
    let (spans, sites) = load_sites(&source)?;
    let file_name = loadup.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    // Romacs's own runtime (its Lisp-written primitives), as every GUI path installs.
    vm.install_lisp_prelude()?;
    vm.eval_source(WRAPPER)?;
    let trace = evaluate_forms(vm, &loadup, &source, &spans, &sites, search)?;
    let rows = trace.rows(vm, sites, search, &file_name)?;
    Ok(Loadup { loadup, forms: spans.len(), rows, form_failures: trace.failures, seconds: 0.0, load_path_len: 0 })
}

#[derive(Default)]
struct Trace {
    failures: Vec<FormFailure>,
    windows: Vec<Window>,
}

/// One invocation of a load site: the file `load` found for it, and the
/// steps of the VM's loader from its first to the next site's.
struct Window {
    site: usize,
    path: Option<PathBuf>,
    from: usize,
    to: usize,
}

fn evaluate_forms(
    vm: &mut Vm, loadup: &Path, source: &str, spans: &[Span], sites: &[Site], search: &[PathBuf],
) -> Result<Trace, String> {
    let mut trace = Trace::default();
    let mut remaining = sites;
    for (k, &(start, end, line)) in spans.iter().enumerate() {
        let (inside, rest) = remaining.split_at(remaining.partition_point(|site| site.form == k));
        remaining = rest;
        let form = &source[start..end];
        let text = rewrite(form, start, inside);
        let from = vm.load_steps().len();
        let logged = log_len(vm)?;
        let site = romacs_vm::host::form_site(loadup, line, form.trim_start().lines().next().unwrap_or(""));
        let outcome = vm.eval_source(&text).map(|_| ());
        drop(site);
        let to = vm.load_steps().len();
        let invoked = invoked_since(vm, logged)?;
        // Attribute this form's loader steps to the sites it invoked, in order.
        let mut cursor = from;
        for site in invoked {
            let path = resolve(search, &sites[site - 1].name);
            let first = first_step(vm, cursor, to, path.as_deref());
            if let Some(begin) = first { cursor = begin + 1; }
            // None: no step of its own (missing file, or stopped before form 1).
            trace.windows.push(Window { site, path, from: first.unwrap_or(to), to });
        }
        if let Err(error) = outcome {
            trace.failures.push(FormFailure { form: k, line, source: form.to_owned(), error });
        }
    }
    // Close each site's window at the next site's own start.
    let windows = &mut trace.windows;
    for i in 0..windows.len() {
        if let Some(next) = windows[i + 1..].iter().map(|w| w.from).find(|&n| n > windows[i].from) {
            windows[i].to = windows[i].to.min(next);
        }
    }
    Ok(trace)
}

impl Trace {
    fn rows(&self, vm: &mut Vm, sites: Vec<Site>, search: &[PathBuf], file: &str) -> Result<Vec<Row>, String> {
        let steps: Vec<Done> = vm.load_steps().iter().map(|step| Done {
            file: vm.load_step_file(step).to_string_lossy().into_owned(), ordinal: step.ordinal, line: step.line,
            ok: step.status == romacs_vm::LoadStepStatus::Ok, error: step.error.clone(), source: step.source.clone(),
        }).collect();
        // The Lisp directory leads the path.
        let gnu = search.first().map_or(Path::new(""), PathBuf::as_path);
        let mut rows = vec![];
        for site in sites {
            let entry = log_entry(vm, site.index)?;
            // A site called again has the steps of its first call and, as
            // its outcome in the log, the file its last call found.
            let calls = || self.windows.iter().filter(|w| w.site == site.index);
            let window = calls().next();
            let path = calls().next_back().and_then(|w| w.path.as_deref());
            let (own, nested) = match (window, path) {
                (Some(w), Some(path)) => split_steps(&steps[w.from.min(steps.len())..w.to.min(steps.len())], path, gnu),
                _ => (vec![], vec![]),
            };
            let outcome = match entry.as_deref() {
                None => self.not_reached(&site, file),
                Some("ok") => Outcome::Complete { forms: own.iter().filter(|s| s.ok).count() },
                Some("absent") => Outcome::Absent,
                Some(error) if own.is_empty() && path.is_none() && error.starts_with("(file-missing") => {
                    Outcome::Missing { error: error.to_owned() }
                }
                Some(error) => partial(vm, &own, error, path),
            };
            rows.push(Row { site, outcome, nested });
        }
        Ok(rows)
    }

    fn not_reached(&self, site: &Site, file: &str) -> Outcome {
        let why = match self.failures.binary_search_by_key(&site.form, |f| f.form) {
            Ok(i) => format!("{file} form {} signalled before this call: {}", site.form + 1, one_line(&self.failures[i].error, 200)),
            Err(_) => format!("{file} form {} completed without calling it (its condition was false in the VM)", site.form + 1),
        };
        Outcome::NotReached { why }
    }
}

fn partial(vm: &mut Vm, own: &[Done], error: &str, path: Option<&Path>) -> Outcome {
    let forms = own.iter().filter(|s| s.ok).count();
    let failed = own.iter().find(|s| !s.ok);
    let line = failed.map_or(0, |step| step.line);
    let source = failed.and_then(|step| step.source.clone()).unwrap_or_default();
    let step_error = failed.and_then(|step| step.error.as_deref()).unwrap_or_default();
    let total = path.map_or(Total::Forms(0), |p| total_forms(vm, p));
    let error = if step_error.is_empty() { error.to_owned() } else { format!("{step_error} | condition {error}") };
    Outcome::Partial { forms, failed: forms + 1, line, source, error, total }
}

/// Reproduce GNU's `build-aux/update-subdirs DIR` run in the C locale
/// (see [`SubdirsEl`]; `None` where it writes no file). A port
/// of the script's loop (update-subdirs:24-37 at the pin): over `*` (glob
/// order; no dotfiles), skip `*.elc *.el term RCS CVS Old =* *~ *.orig *.rej`
/// and non-directories, PREPEND each name, except `obsolete`, which is
/// APPENDED, so the list is reverse glob order with `obsolete` last. We
/// always use C-locale byte order, regardless of the GNU builder's locale.
/// Non-C GNU builds can order mixed-case/punctuation names differently,
/// changing load-path precedence; the pin's names agree under en_US.UTF-8
/// (measured).
///
/// # Errors
/// Returns an error if the directory or one of its entries cannot be read.
pub fn update_subdirs(dir: &Path) -> Result<SubdirsEl, String> {
    use std::os::unix::ffi::OsStrExt;
    let mut names: Vec<std::ffi::OsString> = std::fs::read_dir(dir).map_err(|e| format!("{}: {e}", dir.display()))?
        .map(|e| e.map(|e| e.file_name()).map_err(|e| e.to_string()))
        .collect::<Result<_, _>>()?;
    names.retain(|n| !n.as_bytes().starts_with(b"."));
    names.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
    let (mut list, mut order, mut odd) = (String::new(), std::collections::VecDeque::new(), vec![]);
    for file in names {
        let b = file.as_bytes();
        let skipped = [&b".elc"[..], b".el", b"~", b".orig", b".rej"].iter().any(|s| b.ends_with(s))
            || [&b"term"[..], b"RCS", b"CVS", b"Old"].contains(&b) || b.starts_with(b"=");
        if skipped || !dir.join(&file).is_dir() { continue; }
        if !portable(b) { odd.push(file.to_string_lossy().into_owned()); continue; }
        let file = file.to_string_lossy().into_owned();
        // ONE decision per name for both the text and the names.
        let append = file == "obsolete";
        list = if append { format!("{list} \"{file}\"") } else { format!("\"{file}\" {list}") };
        if append { order.push_back(file) } else { order.push_front(file) }
    }
    Ok(if !odd.is_empty() {
        SubdirsEl::Unsupported(format!("subdirectory names outside the reproduced domain: {}", odd.join(", ")))
    } else if list.is_empty() { SubdirsEl::None } else { SubdirsEl::File { list, names: order.into() } })
}

/// One directory's `subdirs.el` as GNU's build leaves it.
#[derive(Clone, Debug, PartialEq)]
pub enum SubdirsEl {
    /// GNU's build writes none here.
    None,
    /// The script's `$subdirs` string (built by its own string operations)
    /// and the names in it, in order.
    File { list: String, names: Vec<String> },
    /// A name or path outside [`portable`]'s domain: GNU's result is not
    /// reproduced, so NOTHING of this directory's file is applied, and the
    /// drive reports why.
    Unsupported(String),
}

/// The names whose whole path through GNU's build and startup the port
/// reproduces: ASCII letters, digits and `-_.+,@=~`, not starting with `~`.
/// Outside it GNU does things the port does not model: the script writes
/// `"NAME"` unescaped, so the Lisp reader decodes a backslash (`a\z` reads
/// `az`) and a `"` ends the string and breaks the whole form;
/// `expand-file-name` makes `~root` `/root`; lisp/Makefile.in passes the
/// directory set as unquoted shell words, so whitespace or shell syntax in a
/// path splits or expands it; and names need not be UTF-8. The pin's names
/// are all inside it.
fn portable(name: &[u8]) -> bool {
    !name.is_empty() && name[0] != b'~' && name.iter().all(|&b| b.is_ascii_alphanumeric() || b"-_.+,@=~".contains(&b))
}

/// The `subdirs.el` GNU's build leaves in a `load-path` directory:
/// `make -C lisp update-subdirs` (run before bootstrap-emacs is dumped,
/// src/Makefile.in:961) runs the script on every directory of `lisp/` except
/// `cedet%` and `leim%` (`SUBDIRS_SUBDIRS`, lisp/Makefile.in:131,223-226).
/// Directories outside `lisp/` have none. The Makefile's set is `find -type
/// d` (lisp/Makefile.in:121), which does not follow symlinks, so the file
/// seen through a symlinked directory is its TARGET's: decide on the
/// canonical path (`lisp` is canonical).
fn gnu_subdirs_el(lisp: &Path, dir: &Path) -> SubdirsEl {
    use std::os::unix::ffi::OsStrExt;
    let Ok(canonical) = dir.canonicalize() else { return SubdirsEl::None };
    let Ok(rel) = canonical.strip_prefix(lisp) else { return SubdirsEl::None };
    if !rel.components().all(|c| portable(c.as_os_str().as_bytes())) {
        return SubdirsEl::Unsupported(format!("directory {} is outside the reproduced domain", rel.display()));
    }
    let rel = rel.to_string_lossy();
    if rel.starts_with("cedet") || rel.starts_with("leim") { return SubdirsEl::None; }
    // An unreadable directory: the script's `cd` fails and writes nothing.
    update_subdirs(&canonical).unwrap_or(SubdirsEl::None)
}

/// GNU's `normal-top-level-add-to-load-path` (startup.el:472-486): find
/// `(directory-file-name default-directory)` in `load-path`, stopping at the
/// LAST element if it is absent, and splice the expanded `dirs` right after
/// it. Returns the index spliced after. For [`portable`] names relative to
/// an absolute directory, `expand-file-name` is a plain join.
fn add_to_load_path(load_path: &mut Vec<String>, default_directory: &str, dirs: &[String]) -> Option<usize> {
    if load_path.is_empty() { return None; }
    let trimmed = default_directory.trim_end_matches('/');
    let thisdir = if trimmed.is_empty() && default_directory.starts_with('/') { "/" } else { trimmed };
    let mut at = 0;
    while at + 1 < load_path.len() && load_path[at] != thisdir { at += 1; }
    let expanded = dirs.iter().map(|d| Path::new(default_directory).join(d).to_string_lossy().into_owned());
    let insertion = at + 1;
    load_path.splice(insertion..insertion, expanded);
    Some(at)
}

/// `normal-top-level`'s subdirs loop (startup.el:612-638): for each
/// `load-path` entry in turn, INCLUDING entries an earlier `subdirs.el`
/// added, apply that directory's `subdirs.el` with `default-directory` bound
/// to the entry. Each directory's file is applied as GNU applies it for a
/// C-locale build (see [`update_subdirs`]), or not at all and reported.
/// Returns the new path, the entries whose file
/// applied, and `(entry, why)` for each one not applied.
#[must_use]
pub fn apply_subdirs(mut load_path: Vec<String>, lisp: &Path) -> (Vec<String>, Vec<String>, Vec<(String, String)>) {
    let mut applied = vec![];
    let mut skipped = vec![];
    let mut i = 0;
    while i < load_path.len() {
        let dir = load_path[i].clone();
        match gnu_subdirs_el(lisp, Path::new(&dir)) {
            SubdirsEl::None => {}
            SubdirsEl::Unsupported(why) => skipped.push((dir, why)),
            SubdirsEl::File { names, .. } => {
                let before = load_path.len();
                // GNU's TAIL is a cons: a splice before it moves it along.
                if add_to_load_path(&mut load_path, &dir, &names).is_some_and(|at| at < i) { i += load_path.len() - before; }
                applied.push(dir);
            }
        }
        i += 1;
    }
    (load_path, applied, skipped)
}

fn log_len(vm: &mut Vm) -> Result<usize, String> {
    let v = vm.eval_source("(length romacs-loadup--log)")?;
    v.display()?.parse::<usize>().map_err(|e| e.to_string())
}

/// Site indices appended to the log since it had `before` entries, oldest first.
fn invoked_since(vm: &mut Vm, before: usize) -> Result<Vec<usize>, String> {
    let now = log_len(vm)?;
    let v = vm.eval_source(&format!(
        "(let ((l romacs-loadup--log) (n {}) (out nil)) (while (> n 0) (setq out (cons (car (car l)) out) l (cdr l) n (- n 1))) out)",
        now - before
    ))?;
    let text = v.display()?;
    Ok(text.trim_matches(|c| c == '(' || c == ')').split_whitespace().filter_map(|n| n.parse().ok()).collect())
}

/// "ok", "absent", the printed error data, or None when never called.
fn log_entry(vm: &mut Vm, site: usize) -> Result<Option<String>, String> {
    let v = vm.eval_source(&format!(
        "(let ((e (assq {site} romacs-loadup--log))) (cond ((null e) nil) ((eq (cdr e) 'ok) \"ok\") ((eq (cdr e) 'absent) \"absent\") (t (format \"%S\" (cdr (cdr e))))))"
    ));
    let v = match v {
        Ok(v) => v,
        // `format` may itself be broken by a partly loaded GNU file; fall back to prin1 of the data.
        Err(_) => vm.eval_source(&format!(
            "(let ((e (assq {site} romacs-loadup--log))) (cond ((null e) nil) ((eq (cdr e) 'ok) \"ok\") ((eq (cdr e) 'absent) \"absent\") (t (prin1-to-string (cdr (cdr e))))))"
        ))?,
    };
    if v == romacs_vm::Fixed::NIL { return Ok(None); }
    let printed = v.display()?;
    Ok(Some(serde_json::from_str::<String>(&printed).unwrap_or(printed)))
}

/// Where `(load NAME)` finds NAME on `search` (`lisp_layout::locate`), by
/// its true name.
pub(crate) fn resolve(search: &[PathBuf], name: &str) -> Option<PathBuf> {
    crate::lisp_layout::locate(search, name).and_then(|p| p.canonicalize().ok())
}

fn first_step(vm: &Vm, from: usize, to: usize, path: Option<&Path>) -> Option<usize> {
    let path = path?;
    let steps = vm.load_steps();
    (from..to.min(steps.len())).find(|&i| steps[i].ordinal == 1 && vm.load_step_file(&steps[i]) == path)
}

/// A loader step as the report reads it: its file's name, its place and
/// outcome, with a failed form's error and text.
#[derive(Clone, Debug)]
struct Done {
    file: String,
    ordinal: usize,
    line: usize,
    ok: bool,
    error: Option<String>,
    source: Option<String>,
}

/// A nested file as a row names its own: relative to GNU's Lisp directory,
/// `gnu`. A file outside it keeps its whole name.
fn nested_name<'a>(file: &'a str, gnu: &Path) -> &'a str {
    Path::new(file).strip_prefix(gnu).ok().and_then(Path::to_str).unwrap_or(file)
}

/// Split a site's step window into its own file's steps and nested files.
fn split_steps(window: &[Done], path: &Path, gnu: &Path) -> (Vec<Done>, Vec<Nested>) {
    let own_name = path.to_string_lossy();
    let (mut own, mut nested): (Vec<Done>, Vec<Nested>) = (vec![], vec![]);
    let mut started = false;
    for step in window {
        let file = step.file.as_str();
        if file == own_name {
            if step.ordinal == 1 && started { break; }
            started = true;
            own.push(step.clone());
        } else {
            let short = nested_name(file, gnu).to_owned();
            let ok = step.ok;
            let failure = (!ok).then(|| format!("line {} form {}: {}", step.line, step.ordinal,
                                                 step.error.as_deref().unwrap_or("(entered, never finished)")));
            match nested.last_mut() {
                Some(last) if last.0 == short && step.ordinal != 1 => {
                    if ok { last.1 += 1 } else if last.2.is_none() { last.2 = failure }
                }
                _ => nested.push((short, usize::from(ok), failure)),
            }
        }
    }
    (own, nested)
}

/// Top-level forms in FILE by the VM's reader (reading only; nothing is evaluated).
fn total_forms(vm: &mut Vm, path: &Path) -> Total {
    let Ok(bytes) = std::fs::read(path) else { return Total::Forms(0) };
    let Ok(text) = String::from_utf8(bytes) else { return Total::ReaderStopped { at: 1, error: "not UTF-8".into() } };
    let mut at = 0;
    let mut n = 0;
    loop {
        match vm.read_source(&text[at..]) {
            Ok(Some((_, used))) => { n += 1; at += used; }
            Ok(None) => return Total::Forms(n),
            Err(error) => return Total::ReaderStopped { at: n + 1, error },
        }
    }
}

#[cfg(test)]
#[path = "loadup/tests.rs"]
mod tests;
