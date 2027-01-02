//! The checking thread: one per process, holding every dictionary it has
//! loaded, so a language switch costs no load and the command loop never
//! waits on one. Requests arrive over a channel; each answer goes to the
//! requester's own receiver, and a check's arrival calls its WAKE.

use super::check::{misspelled, suggest};
use super::dict::{Dictionary, Language, script_of};
use std::collections::HashMap;
use std::ops::Range;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

/// Called on the thread once a check's answer is sent.
pub type Wake = Arc<dyn Fn() + Send + Sync>;

/// A check: SPANS' texts against LANGUAGES.
pub struct Job {
    pub languages: Vec<Language>,
    pub spans: Vec<String>,
}

/// A check's answer: for each span, its misspelled character ranges, and
/// the languages that failed to load, with why.
#[derive(Debug, Default, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct Checked {
    pub errors: Vec<Vec<Range<usize>>>,
    pub problems: Vec<String>,
}

/// Where a check's answer is put, once: plain data, so a text holding the
/// slot of a check out is still data a world image may copy.
// CELL(Plain): spell check answer slot holding plain character ranges, no Lisp value
pub type SpellAnswer = Arc<Mutex<Option<Checked>>>;

/// An answer a check owes its slot, put there when this is dropped: one
/// dropped unserved, as when the thread ends with it queued, flags nothing,
/// so no text waits for ever.
struct Owed {
    // CELL(Plain): spell check answer slot, no Lisp value
    slot: SpellAnswer,
    checked: Checked,
}

impl Drop for Owed {
    fn drop(&mut self) {
        if let Ok(mut slot) = self.slot.lock() { *slot = Some(std::mem::take(&mut self.checked)); }
    }
}

/// The answer in ANSWER, if it arrived.
#[must_use]
pub fn take(answer: &SpellAnswer) -> Option<Checked> {
    answer.lock().ok().and_then(|mut slot| slot.take())
}

enum Request {
    /// OWED before WAKE: dropped unserved, the slot is filled before the
    /// receiver of an `arrival` disconnects.
    Check { job: Job, owed: Owed, wake: Option<Wake> },
    Suggest { languages: Vec<Language>, word: String, reply: Sender<Vec<String>> },
    Accept { word: String },
    Retry { languages: Vec<Language> },
}

/// What the thread holds: its dictionaries, and the words accepted this
/// session, given to each dictionary it loads later.
#[derive(Default)]
struct Worker {
    loaded: HashMap<Language, Result<Dictionary, String>>,
    session: Vec<String>,
}

impl Worker {
    /// LANGUAGES' dictionaries, loading those not loaded, and the problems
    /// of those that failed.
    fn dictionaries(&mut self, languages: &[Language]) -> (Vec<&Dictionary>, Vec<String>) {
        for language in languages {
            if !self.loaded.contains_key(language) {
                let mut loaded = Dictionary::load(language);
                if let Ok(d) = &mut loaded {
                    let script = d.script;
                    self.session.iter().filter(|w| script_of(w) == script).for_each(|w| d.add(w));
                }
                self.loaded.insert(language.clone(), loaded);
            }
        }
        let mut found = Vec::new();
        let mut problems = Vec::new();
        for language in languages {
            match self.loaded.get(language) {
                Some(Ok(d)) => found.push(d),
                Some(Err(e)) => problems.push(e.clone()),
                None => {}
            }
        }
        (found, problems)
    }

    fn serve(&mut self, request: Request) {
        match request {
            Request::Check { job, mut owed, wake } => {
                // A panic in a dictionary answers with nothing flagged.
                owed.checked = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    let (dicts, problems) = self.dictionaries(&job.languages);
                    Checked { errors: job.spans.iter().map(|text| misspelled(&dicts, text)).collect(), problems }
                })).unwrap_or_default();
                drop(owed);
                if let Some(wake) = wake { wake(); }
            }
            Request::Suggest { languages, word, reply } => {
                let (dicts, _) = self.dictionaries(&languages);
                let _ = reply.send(suggest(&dicts, &word));
            }
            Request::Accept { word } => {
                let script = script_of(&word);
                self.loaded.values_mut().flatten().filter(|d| d.script == script).for_each(|d| d.add(&word));
                self.session.push(word);
            }
            Request::Retry { languages } => self.loaded.retain(|language, loaded| loaded.is_ok() || !languages.contains(language)),
        }
    }
}

/// The thread's request channel, once it has started.
static REQUESTS: OnceLock<Sender<Request>> = OnceLock::new();

/// The thread's request channel, started on first use.
fn requests() -> &'static Sender<Request> {
    REQUESTS.get_or_init(|| {
        let (sender, receiver) = mpsc::channel::<Request>();
        // HOST(acquisition): spawn the process-wide background spell-checking thread
        let spawned = std::thread::Builder::new().name("spell".into()).spawn(move || {
            let mut worker = Worker::default();
            for request in receiver {
                worker.serve(request);
            }
        });
        // A thread that cannot start drops the receiver: every request
        // then finds its answer channel closed, and nothing is flagged.
        drop(spawned);
        sender
    })
}

/// Load those of LANGUAGES that failed again at their next use: for what
/// the user asks, never for a paint. A check sent after this sees it, and
/// the dictionaries that loaded stay. With no thread yet, none has failed.
pub fn retry(languages: &[Language]) {
    if let Some(requests) = REQUESTS.get() { let _ = requests.send(Request::Retry { languages: languages.to_vec() }); }
}

/// Check JOB on the thread; WAKE, if any, is called once the answer is in
/// the slot returned. With the thread gone, it answers at once, flagging
/// nothing.
#[must_use]
pub fn check(job: Job, wake: Option<Wake>) -> SpellAnswer {
    let answer = SpellAnswer::default();
    let owed = Owed { slot: answer.clone(), checked: Checked::default() };
    let _ = requests().send(Request::Check { job, owed, wake });
    answer
}

/// A wake for a check its caller waits for. It tells the receiver, then
/// calls NEXT, even if the caller quit its wait and dropped the receiver.
/// With the thread gone it disconnects, the answer in its slot all the same.
#[must_use]
pub fn arrival(next: Option<Wake>) -> (Wake, Receiver<()>) {
    let (told, arrived) = mpsc::channel();
    let wake = Arc::new(move || {
        let _ = told.send(());
        if let Some(next) = &next { next(); }
    });
    (wake, arrived)
}

/// Suggestions for WORD from LANGUAGES, computed on the thread.
#[must_use]
pub fn suggestions(languages: Vec<Language>, word: String) -> Receiver<Vec<String>> {
    let (reply, answer) = mpsc::channel();
    let _ = requests().send(Request::Suggest { languages, word, reply });
    answer
}

/// How many words were accepted this session: a text whose marks predate
/// the latest accept checks again.
static ACCEPTED: AtomicU64 = AtomicU64::new(0);

/// Accept WORD for the rest of the session, in every dictionary of its
/// script, loaded or still to load. A check sent after this sees it.
pub fn accept(word: String) {
    let _ = requests().send(Request::Accept { word });
    ACCEPTED.fetch_add(1, Ordering::Relaxed);
}

/// The count of words accepted so far (`accept`).
#[must_use]
pub fn accepted() -> u64 {
    ACCEPTED.load(Ordering::Relaxed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn fixture(dir: &std::path::Path) -> Language {
        std::fs::write(dir.join("t.aff"), "SET UTF-8\nSFX S Y 1\nSFX S 0 s .\n").expect("aff");
        std::fs::write(dir.join("t.dic"), "2\nhello\nworld/S\n").expect("dic");
        std::fs::write(dir.join("personal"), "Romacs\n").expect("personal");
        Language { name: "t".into(), aff: dir.join("t.aff"), dic: dir.join("t.dic"), personal: Some(dir.join("personal")) }
    }

    /// JOB's answer, in its slot by the time its arrival is told.
    fn checked(job: Job) -> Checked {
        let (wake, arrived) = arrival(None);
        let answer = check(job, Some(wake));
        arrived.recv().expect("told");
        take(&answer).expect("answered")
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("romacs-spell-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    #[test]
    fn checks_on_the_thread_with_personal_and_session_words() {
        let dir = scratch("thread");
        let language = fixture(&dir);
        let job = |text: &str| Job { languages: vec![language.clone()], spans: vec![text.into()] };
        let answer = checked(job("hello Romacs wrld zork"));
        assert_eq!(answer.errors, [vec![13..17, 18..22]]);
        accept("zork".into());
        let answer = checked(job("zork worlds"));
        assert_eq!(answer.errors, [Vec::<Range<usize>>::new()]);
        let first = suggestions(vec![language], "helo".into()).recv().expect("suggestions");
        assert_eq!(first.first().map(String::as_str), Some("hello"));
        std::fs::remove_dir_all(dir).expect("cleanup");
    }

    /// What no dictionary can hold: a byte that is not UTF-8.
    const BROKEN: &[u8] = b"1\nhe\xffllo\n";

    /// WORKER's answer to a check of TEXT, as a frame asks for one.
    fn served(worker: &mut Worker, languages: &[Language], text: &str) -> Checked {
        let slot = SpellAnswer::default();
        let owed = Owed { slot: slot.clone(), checked: Checked::default() };
        worker.serve(Request::Check { job: Job { languages: languages.to_vec(), spans: vec![text.into()] }, owed, wake: None });
        take(&slot).expect("answered")
    }

    /// A failed dictionary is read again only when asked for by name, and
    /// one that loaded is never read again, even if its file broke since.
    #[test]
    fn a_retry_reads_again_only_the_failed_dictionaries_it_names() {
        let (good, bad) = (scratch("retry-good"), scratch("retry-bad"));
        let languages = [fixture(&good), fixture(&bad)];
        let [loaded, failed] = &languages;
        std::fs::write(&failed.dic, BROKEN).expect("break");
        let mut worker = Worker::default();
        let problems = served(&mut worker, &languages, "wrld").problems;
        assert!(matches!(problems.as_slice(), [problem] if problem.contains("UTF-8")), "{problems:?}");

        fixture(&bad);
        std::fs::write(&loaded.dic, BROKEN).expect("break");
        assert_eq!(served(&mut worker, &languages, "wrld").problems, problems, "a frame reads nothing again");
        worker.serve(Request::Retry { languages: vec![loaded.clone()] });
        assert_eq!(served(&mut worker, &languages, "wrld").problems, problems, "another language was named");
        worker.serve(Request::Retry { languages: languages.to_vec() });
        assert_eq!(served(&mut worker, &languages, "hello wrld wrld"), Checked { errors: vec![vec![6..10, 11..15]], problems: Vec::new() });
        for dir in [good, bad] { std::fs::remove_dir_all(dir).expect("cleanup"); }
    }

    /// The answer of a check sent before its languages were chosen again
    /// may come after: it neither fails the text nor settles its words.
    #[test]
    fn an_answer_from_before_a_retry_is_ignored() {
        let failed = || Checked { errors: vec![Vec::new()], problems: vec!["t: broken".into()] };
        let language = Language { name: "t".into(), aff: "/t.aff".into(), dic: "/t.dic".into(), personal: None };
        let mut text = crate::spell::SpellText::default();
        text.set_languages(vec![language.clone()]);
        let old = SpellAnswer::default();
        text.out = Some((text.marks.begin(std::slice::from_ref(&(0..5))), old.clone()));
        text.set_languages(vec![language]);
        *old.lock().expect("slot") = Some(failed());
        assert!(!text.land());
        assert!(text.problems().is_empty() && text.take_notice().is_none() && !text.settled(0..5));
        // The next one is no older than the choice: it counts.
        text.out = Some((text.marks.begin(std::slice::from_ref(&(0..5))), Arc::new(Mutex::new(Some(failed())))));
        assert!(!text.land());
        assert_eq!(text.take_notice().as_deref(), Some("t: broken"));
        assert!(text.take_notice().is_none() && text.settled(0..5));
    }

    /// A check of nothing, and the slot its answer goes to.
    fn request(wake: Wake) -> (Request, SpellAnswer) {
        let slot = SpellAnswer::default();
        let owed = Owed { slot: slot.clone(), checked: Checked::default() };
        (Request::Check { job: Job { languages: Vec::new(), spans: Vec::new() }, owed, wake: Some(wake) }, slot)
    }

    /// A caller told of an arrival reads the slot at once, and one that
    /// quit its wait leaves the answer to the loop, which must still wake.
    #[test]
    fn an_arrival_follows_its_answer_and_wakes_the_loop_with_no_one_waiting() {
        let slot = Arc::new(OnceLock::<SpellAnswer>::new());
        let (looked, found) = mpsc::channel();
        let (wake, arrived) = arrival(Some(Arc::new({
            let slot = slot.clone();
            move || { let _ = looked.send(slot.get().and_then(take).is_some()); }
        })));
        drop(arrived);
        let (request, answer) = request(wake);
        slot.set(answer).expect("unset");
        Worker::default().serve(request);
        assert_eq!(found.try_recv(), Ok(true));
    }

    /// A check queued when the thread ends ends its caller's wait, and its
    /// text has no check out, so later frames check it again.
    #[test]
    fn a_check_dropped_unserved_leaves_no_text_waiting() {
        let (wake, arrived) = arrival(None);
        let (request, slot) = request(wake);
        let mut text = crate::spell::SpellText::default();
        text.out = Some((text.marks.begin(&[]), slot));
        drop(request);
        assert_eq!(arrived.try_recv(), Err(mpsc::TryRecvError::Disconnected));
        text.land();
        assert!(!text.out());
    }

    #[test]
    fn a_missing_language_is_a_problem_not_a_flag() {
        let missing = Language { name: "xx".into(), aff: "/nonexistent/xx.aff".into(), dic: "/nonexistent/xx.dic".into(), personal: None };
        let answer = checked(Job { languages: vec![missing], spans: vec!["anything".into()] });
        assert_eq!(answer.errors, [Vec::<Range<usize>>::new()]);
        assert_eq!(answer.problems.len(), 1);
    }
}
