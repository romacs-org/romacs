//! One account: its folder list, a full pass, the sync thread that runs
//! passes on wake-ups and polls, and the IDLE thread that wakes it.

use super::folder::{FolderError, FolderJob, FolderReport, Run, sync_folder};
use super::layout::{local_name, selectable};
use super::{Statuses, StopSignal, SyncHost, Wake, account_status};
use crate::db::schema::open_reader;
use crate::lock::hold;
use crate::model::{AccountStatus, SyncState};
use crate::net::imap::{ImapClient, TimeoutControl};
use crate::net::imap_parse::{IdleEvent, UntaggedEvent};
use crate::net::{AccountConfig, ErrorKind, ImapConfig, NetError, NetTimeouts};
use crate::now_unix;
use crossbeam_channel::{Receiver, RecvTimeoutError, Sender};
use rusqlite::Connection;
use serde::Serialize;
use std::io::{Read, Write};
use std::path::PathBuf;
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// Folders other than the IDLE one are polled this often.
const POLL: Duration = Duration::from_mins(5);
/// One IDLE command lasts at most this long (servers drop IDLE near 30 min).
const IDLE_SLICE: Duration = Duration::from_mins(10);
const BACKOFF_FIRST: Duration = Duration::from_secs(30);
const BACKOFF_MAX: Duration = Duration::from_mins(15);

/// What an account thread needs.
#[derive(Debug, Clone)]
pub struct AccountCtx {
    pub name: String,
    pub imap: ImapConfig,
    /// The account's Maildir relative to the mail root.
    pub maildir: String,
    pub root: PathBuf,
    pub index_path: PathBuf,
}

impl AccountCtx {
    /// Build from a `configure` account; `None` when it does not sync.
    #[must_use]
    pub fn new(account: &AccountConfig, root: PathBuf, index_path: PathBuf) -> Option<Self> {
        Some(Self {
            name: account.name.clone(),
            imap: account.imap.clone()?,
            maildir: account.maildir.trim_matches('/').to_owned(),
            root,
            index_path,
        })
    }

    fn idle_folder(&self) -> Option<&str> {
        self.imap.idle.as_deref().filter(|f| !f.is_empty())
    }

    fn start_idle(&self, tx: &Sender<Wake>, stop: &Arc<StopSignal>) -> Option<JoinHandle<()>> {
        let folder = self.idle_folder()?.to_owned();
        let imap = self.imap.clone();
        let tx = tx.clone();
        let stop = Arc::clone(stop);
        Some(std::thread::spawn(move || {
            run_idle(&imap, &folder, &tx, &stop);
        }))
    }
}

/// The account's folders in pass order, starting with INBOX.
///
/// # Errors
/// `LIST` failures.
pub fn list_jobs<S: std::io::Read + std::io::Write>(
    client: &mut ImapClient<S>,
    ctx: &AccountCtx,
) -> Result<Vec<FolderJob>, NetError> {
    let mut jobs: Vec<FolderJob> = client
        .list("", "*")?
        .into_iter()
        .filter(selectable)
        .filter_map(|info| {
            let mode = ctx.imap.folder_mode(&info.name)?;
            let name = local_name(&info)?;
            let local_rel = if ctx.maildir.is_empty() {
                name
            } else {
                format!("{}/{name}", ctx.maildir)
            };
            Some(FolderJob {
                account: ctx.name.clone(),
                announce: ctx.idle_folder() == Some(info.name.as_str()),
                server: info.name,
                dir: ctx.root.join(&local_rel),
                local_rel,
                mode,
            })
        })
        .collect();
    jobs.sort_by(|a, b| pass_order(a).cmp(&pass_order(b)));
    Ok(jobs)
}

/// INBOX first in every pass, then the IDLE folder, then by name: new mail
/// is first seen in INBOX (and tagged `inbox`), not in Gmail's All Mail.
fn pass_order(job: &FolderJob) -> (bool, bool, &str) {
    (
        !job.server.eq_ignore_ascii_case("INBOX"),
        !job.announce,
        &job.server,
    )
}

/// One account's dry-run report.
#[derive(Debug, Serialize)]
pub struct AccountReport {
    pub name: String,
    pub error: Option<String>,
    pub folders: Vec<FolderResult>,
}

/// One folder's dry-run report, or why it failed.
#[derive(Debug, Serialize)]
#[serde(untagged)]
pub enum FolderResult {
    Ok(FolderReport),
    Failed { folder: String, error: String },
}

/// Plan every folder of the account without writing anything anywhere.
#[must_use]
pub fn dry_run(ctx: &AccountCtx) -> AccountReport {
    let mut report = AccountReport {
        name: ctx.name.clone(),
        error: None,
        folders: Vec::new(),
    };
    let result = (|| -> Result<(), String> {
        let reader = open_reader(&ctx.index_path).map_err(|e| e.to_string())?;
        let mut client =
            ImapClient::connect(&ctx.imap, NetTimeouts::default()).map_err(|e| e.to_string())?;
        for job in list_jobs(&mut client, ctx).map_err(|e| e.to_string())? {
            report
                .folders
                .push(run_job(&mut client, &reader, job, &Run::Dry)?);
        }
        let _ = client.logout();
        Ok(())
    })();
    report.error = result.err();
    report
}

/// A folder failure is a result. A broken connection ends either kind of pass.
fn run_job(
    client: &mut ImapClient,
    reader: &Connection,
    job: FolderJob,
    run: &Run<'_>,
) -> Result<FolderResult, String> {
    match sync_folder(client, reader, &job, run) {
        Ok(report) => Ok(FolderResult::Ok(report)),
        Err(FolderError::Folder(error)) => Ok(FolderResult::Failed {
            folder: job.server,
            error,
        }),
        Err(FolderError::Net(error)) => Err(format!("{}: {error}", job.server)),
    }
}

/// Run the account until told to stop: a pass at start, then one per wake-up
/// or poll, with backoff after failures.
pub(super) fn run_with_folders(
    ctx: &AccountCtx,
    rx: &Receiver<Wake>,
    tx: &Sender<Wake>,
    stop: &Arc<StopSignal>,
    host: &dyn SyncHost,
    statuses: &Statuses,
    listed: impl Fn(&[FolderJob]),
) {
    // A stopped thread's last word would overwrite what replaced it.
    let set_status = |s: AccountStatus| {
        let mut map = hold(statuses);
        if !stop.is_set() {
            map.insert(s.name.clone(), s);
        }
        drop(map);
        host.status_changed();
    };
    let idle = account_loop(ctx, rx, tx, stop, host, set_status, &listed);
    stop.set();
    if let Some(idle) = idle {
        let _ = idle.join();
    }
}

fn account_loop(
    ctx: &AccountCtx,
    rx: &Receiver<Wake>,
    tx: &Sender<Wake>,
    stop: &Arc<StopSignal>,
    host: &dyn SyncHost,
    set_status: impl Fn(AccountStatus),
    listed: &impl Fn(&[FolderJob]),
) -> Option<JoinHandle<()>> {
    let mut idle = None;
    let mut client = None;
    let mut reader = None;
    let mut failures = 0u32;
    let mut wake = Wake::All;
    let mut poll = Instant::now() + POLL;
    let mut last = None;
    while wake != Wake::Stop && !stop.is_set() {
        set_status(account_status(&ctx.name, SyncState::Syncing, None, last));
        let error = match pass(&mut client, &mut reader, ctx, &wake, host, stop, listed) {
            Ok(errors) => {
                if wake == Wake::All {
                    poll = Instant::now() + POLL;
                }
                failures = 0;
                last = Some(now_unix());
                (!errors.is_empty()).then(|| errors.join("; "))
            }
            Err(e) => {
                client = None;
                failures += 1;
                Some(e)
            }
        };
        let state = if error.is_some() { SyncState::Failed } else { SyncState::Idle };
        set_status(account_status(&ctx.name, state, error, last));
        if idle.is_none() && client.as_ref().is_some_and(|c| c.has_capability("IDLE")) {
            idle = ctx.start_idle(tx, stop);
        }
        wake = next_wake(rx, failures, poll);
    }
    idle
}

fn next_wake(rx: &Receiver<Wake>, failures: u32, poll: Instant) -> Wake {
    let wait = if failures == 0 {
        poll.saturating_duration_since(Instant::now())
    } else {
        backoff(failures)
    };
    match rx.recv_timeout(wait) {
        Ok(Wake::Stop) | Err(RecvTimeoutError::Disconnected) => Wake::Stop,
        Ok(wake) => {
            let queued = rx.try_iter().fold(wake, Wake::merge);
            if Instant::now() >= poll { queued.merge(Wake::All) } else { queued }
        }
        Err(RecvTimeoutError::Timeout) => Wake::All,
    }
}

/// One pass over the woken folders; folder errors are collected, a
/// connection error ends the pass.
fn pass(
    client: &mut Option<ImapClient>,
    reader: &mut Option<Connection>,
    ctx: &AccountCtx,
    wake: &Wake,
    host: &dyn SyncHost,
    stop: &StopSignal,
    listed: &impl Fn(&[FolderJob]),
) -> Result<Vec<String>, String> {
    if client.as_mut().is_some_and(|c| c.noop().is_err()) {
        *client = None;
    }
    let c = match client {
        Some(c) => c,
        None => client.insert(
            ImapClient::connect(&ctx.imap, NetTimeouts::default()).map_err(|e| e.to_string())?,
        ),
    };
    let r = match reader {
        Some(r) => &*r,
        None => reader.insert(open_reader(&ctx.index_path).map_err(|e| e.to_string())?),
    };
    let mut errors = Vec::new();
    let jobs = list_jobs(c, ctx).map_err(|e| e.to_string())?;
    listed(&jobs);
    for job in jobs {
        if stop.is_set() {
            break;
        }
        if let Wake::Folder(only) = wake
            && *only != job.server
        {
            continue;
        }
        if let FolderResult::Failed { folder, error } = run_job(c, r, job, &Run::Real(host))? {
            errors.push(format!("{folder}: {error}"));
        }
    }
    Ok(errors)
}

/// Why a connection watches the IDLE folder no more.
enum Lost {
    /// It never watched, or broke: mail can come unseen.
    Unwatched(NetError),
    /// The server answered NO or BAD to IDLE.
    Refused(NetError),
}

impl From<NetError> for Lost {
    fn from(err: NetError) -> Self {
        Self::Unwatched(err)
    }
}

impl Lost {
    fn in_idle(err: NetError) -> Self {
        if err.kind == ErrorKind::ImapRefused { Self::Refused(err) } else { Self::Unwatched(err) }
    }
}

/// What the watch of the IDLE folder knows from one connection to the next.
#[derive(Default)]
struct IdleWatch {
    /// Connections lost since an IDLE round last completed.
    failures: u32,
    /// Mail can have come that nobody saw.
    missed: bool,
}

impl IdleWatch {
    /// The folder is open again: whether to look for what was missed.
    fn examined(&mut self) -> bool {
        std::mem::take(&mut self.missed)
    }

    fn held(&mut self) {
        self.failures = 0;
    }

    /// A server that goes on refusing IDLE leaves the folder to the full
    /// poll, rather than have a pass for each try.
    fn lost(&mut self, lost: &Lost) {
        self.missed |= self.failures == 0 || matches!(lost, Lost::Unwatched(_));
        self.failures += 1;
    }
}

/// Watch the IDLE folder until stopped or the account thread is gone.
fn run_idle(imap: &ImapConfig, folder: &str, tx: &Sender<Wake>, stop: &StopSignal) {
    keep_watch(
        stop,
        |watch| {
            let end = watch_folder(imap, folder, tx, stop, watch);
            stop.hold_idle(None);
            end
        },
        |err| {
            let _ = writeln!(std::io::stderr(), "romacs-mail: IDLE on {folder} at {}: {err}", imap.host);
        },
        |wait| sleep_unless_stopped(wait, stop),
    );
}

/// `connect` again after each loss, ever later until an IDLE round completes.
/// `tell` of the second loss in a row: a single one is common.
fn keep_watch(
    stop: &StopSignal,
    mut connect: impl FnMut(&mut IdleWatch) -> Result<(), Lost>,
    tell: impl Fn(&NetError),
    wait: impl Fn(Duration),
) {
    let mut watch = IdleWatch::default();
    while !stop.is_set() && let Err(lost) = connect(&mut watch) {
        // To stop cuts the socket, which is no failure.
        if stop.is_set() {
            return;
        }
        watch.lost(&lost);
        if watch.failures == 2 {
            let (Lost::Unwatched(err) | Lost::Refused(err)) = &lost;
            tell(err);
        }
        wait(backoff(watch.failures));
    }
}

/// Watch `folder` on a connection of its own, whose socket a stop cuts.
fn watch_folder(
    imap: &ImapConfig,
    folder: &str,
    tx: &Sender<Wake>,
    stop: &StopSignal,
    watch: &mut IdleWatch,
) -> Result<(), Lost> {
    let mut client = ImapClient::connect(imap, NetTimeouts::default())?;
    let socket = client
        .socket()
        .map_err(|e| NetError::new(ErrorKind::Network, format!("no second handle on the socket: {e}")))?;
    if !stop.hold_idle(Some(socket)) {
        return Ok(());
    }
    idle_on(&mut client, folder, tx, stop, watch)
}

/// Hold IDLE on `folder` (read-only) and wake the account thread on any
/// mailbox event, and at once for what was missed.  Returns when stopped or
/// the account thread is gone.
fn idle_on<S: Read + Write + TimeoutControl>(
    client: &mut ImapClient<S>,
    folder: &str,
    tx: &Sender<Wake>,
    stop: &StopSignal,
    watch: &mut IdleWatch,
) -> Result<(), Lost> {
    client.examine(folder)?;
    let wake = || tx.send(Wake::Folder(folder.to_owned())).is_ok();
    if watch.examined() && !wake() {
        return Ok(());
    }
    while !stop.is_set() {
        let event = client.idle(IDLE_SLICE).map_err(Lost::in_idle)?;
        if let IdleEvent::Event(UntaggedEvent::Bye(why)) = event {
            return Err(NetError::new(ErrorKind::Network, format!("the server said BYE: {why}")).into());
        }
        watch.held();
        if event != IdleEvent::Timeout && !wake() {
            return Ok(());
        }
    }
    Ok(())
}

fn sleep_unless_stopped(d: Duration, stop: &StopSignal) {
    let end = Instant::now() + d;
    while Instant::now() < end && !stop.is_set() {
        std::thread::sleep(
            Duration::from_secs(1).min(end.saturating_duration_since(Instant::now())),
        );
    }
}

fn backoff(failures: u32) -> Duration {
    BACKOFF_FIRST
        .saturating_mul(1 << failures.saturating_sub(1).min(8))
        .min(BACKOFF_MAX)
}

#[cfg(test)]
mod tests {
    use super::{FolderJob, Lost, StopSignal, Wake, backoff, idle_on, keep_watch, next_wake, pass_order};
    use crate::net::{ErrorKind, ImapClient, NetError, TimeoutControl};
    use std::cell::RefCell;
    use std::io::{self, Read, Write};
    use std::time::{Duration, Instant};

    #[test]
    fn busy_inbox_does_not_postpone_full_poll() {
        let (tx, rx) = crossbeam_channel::unbounded();
        tx.send(Wake::Folder("INBOX".into())).expect("folder");
        assert_eq!(next_wake(&rx, 0, Instant::now()), Wake::All);
    }

    #[test]
    fn inbox_syncs_first() {
        let job = |server: &str, announce: bool| FolderJob {
            account: "A".into(),
            server: server.into(),
            local_rel: String::new(),
            dir: std::path::PathBuf::new(),
            mode: crate::net::SyncMode::TwoWay,
            announce,
        };
        let mut jobs = [
            job("[Gmail]/All Mail", false),
            job("Archive", true),
            job("INBOX", false),
            job("[Gmail]/Spam", false),
        ];
        jobs.sort_by(|a, b| pass_order(a).cmp(&pass_order(b)));
        let order: Vec<&str> = jobs.iter().map(|j| j.server.as_str()).collect();
        assert_eq!(
            order,
            vec!["INBOX", "Archive", "[Gmail]/All Mail", "[Gmail]/Spam"]
        );
    }

    #[test]
    fn queued_stop_and_disconnect_both_end_backoff() {
        let (tx, rx) = crossbeam_channel::unbounded();
        tx.send(Wake::Folder("Sent".into())).expect("folder");
        tx.send(Wake::Stop).expect("stop");
        assert_eq!(next_wake(&rx, 4, Instant::now()), Wake::Stop);
        drop(tx);
        assert_eq!(next_wake(&rx, 4, Instant::now()), Wake::Stop);
    }

    #[test]
    fn backoff_grows_and_caps() {
        assert_eq!(backoff(1), Duration::from_secs(30));
        assert_eq!(backoff(2), Duration::from_mins(1));
        assert_eq!(backoff(40), Duration::from_mins(15));
    }

    #[test]
    fn idle_recovery_wakes_once() {
        let broken = |why: &str| Lost::Unwatched(NetError::new(ErrorKind::Network, why));
        let refused = || Lost::Refused(NetError::new(ErrorKind::ImapRefused, "no IDLE"));
        let stop = StopSignal::default();
        let (mut round, mut wakes) = (0, Vec::new());
        let (told, waits) = (RefCell::default(), RefCell::default());
        keep_watch(
            &stop,
            |watch| {
                round += 1;
                if round == 2 {
                    return Err(broken("no EXAMINE"));
                }
                wakes.push((round, watch.examined()));
                if [1, 5].contains(&round) {
                    watch.held();
                }
                if round == 6 {
                    stop.set();
                }
                Err(if [1, 6].contains(&round) { broken("cut") } else { refused() })
            },
            |err| Vec::push(&mut told.borrow_mut(), err.message.clone()),
            |wait| Vec::push(&mut waits.borrow_mut(), wait.as_secs()),
        );
        assert_eq!(
            (wakes, told.into_inner(), waits.into_inner()),
            (
                // Round 3 recovers. IDLE is then refused, and held again in round 5.
                vec![(1, false), (3, true), (4, false), (5, false), (6, true)],
                vec!["no EXAMINE".to_owned()],
                vec![30, 60, 120, 240, 30],
            )
        );
    }

    /// A connection on which the server says just this.
    struct Said(&'static [u8]);

    impl Read for Said {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            self.0.read(buf)
        }
    }

    impl Write for Said {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            Ok(buf.len())
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    impl TimeoutControl for Said {
        fn set_read_timeout(&self, _: Option<Duration>) -> io::Result<()> {
            Ok(())
        }
    }

    /// The wakes that each connection to a server that says `said` sends.
    fn wakes(said: &[&'static str]) -> Vec<usize> {
        let (tx, rx) = crossbeam_channel::unbounded();
        let stop = StopSignal::default();
        let mut wakes = Vec::new();
        let mut said = said.iter();
        keep_watch(
            &stop,
            |watch| {
                let Some(said) = said.next() else { return Ok(()) };
                let (mut client, _) = ImapClient::from_connected_stream(Said(said.as_bytes()), Duration::ZERO)?;
                let end = idle_on(&mut client, "INBOX", &tx, &stop, watch);
                wakes.push(rx.try_iter().count());
                end
            },
            |_| {},
            |_| {},
        );
        wakes
    }

    #[test]
    fn a_broken_idle_wakes_again_and_a_refused_one_does_not() {
        const CUT: &str = "* OK hello\r\nA0001 OK examined\r\n";
        const GARBLED: &str = "* OK hello\r\nA0001 OK examined\r\n* 1 FETCH (UID\r\n";
        const REFUSED: &str = "* OK hello\r\nA0001 OK examined\r\nA0002 BAD no IDLE\r\n";
        let seen = [CUT, GARBLED, REFUSED].map(|then| wakes(&[CUT, then, then, then]));
        assert_eq!(seen, [[0, 1, 1, 1], [0, 1, 1, 1], [0, 1, 0, 0]]);
    }
}
