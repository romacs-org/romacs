use super::*;
use crate::file_watch::snapshot::Changes;
use crate::file_watch::table::{Action, Client, IN_DELETE_SELF, IN_UNMOUNT, Spec, Table, Target, request_mask};
use std::fs;
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::{DirEntryExt, PermissionsExt, symlink};
use std::time::{Duration, Instant, UNIX_EPOCH};

fn read_listing(dir: &Path) -> Listing {
    let dir_meta = fs::metadata(dir).unwrap();
    let device = dir_meta.dev();
    fs::read_dir(dir)
        .unwrap()
        .map(|entry| {
            let entry = entry.unwrap();
            (entry.file_name().into_vec(), (device, entry.ino()))
        })
        .collect()
}

fn synthetic_listing(count: usize) -> Listing {
    (0..count)
        .map(|i| (format!("f{i:05}").into_bytes(), (1, u64::try_from(i + 1).unwrap())))
        .collect()
}

fn synthetic_stamp(id: Identity, secs: u64, length: u64) -> Stamp {
    Stamp {
        identity: id,
        modified: UNIX_EPOCH + Duration::from_secs(secs),
        length,
        attributes: (0o100_644, 1000, 1000, 1),
        changed: (i64::try_from(secs).unwrap(), 0),
    }
}

#[test]
fn idle_sampling_stays_bounded_and_eventually_delivers_at_1_1000_and_10000_entries() {
    let stop = AtomicBool::new(false);
    let no_deferred = BTreeSet::new();

    for count in [1usize, 1_000, 10_000] {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        for i in 0..count {
            fs::write(dir.join(format!("f{i:05}")), "x").unwrap();
        }
        let listing = read_listing(dir);
        assert_eq!(listing.len(), count);

        // Place registration baseline strictly after initial file writes so idle
        // sweeps emit zero spurious events even under coarse filesystem clocks.
        let since = host::clock() + Duration::from_mins(1);
        let mut sample = Sample::with_since(1, since);
        let mut table = Table::default();
        let watch_id = table.add(
            1,
            1,
            request_mask(true, true),
            Spec {
                target: Target::Directory(dir.as_os_str().as_bytes().to_vec()),
                change: true,
                attributes: true,
                client: Client::Callback,
            },
        );

        let full_sweep_ticks = count.div_ceil(SAMPLE_BATCH_LIMIT);
        let mut seen_in_sweep = HashSet::new();
        let sweep_start = Instant::now();
        for _ in 0..full_sweep_ticks {
            let probes = sample.plan_batch(&listing, &no_deferred, true, |_| false, SAMPLE_BATCH_LIMIT);
            assert_eq!(
                probes.len(),
                SAMPLE_BATCH_LIMIT.min(count),
                "count={count}: tick probed {} entries, expected {}",
                probes.len(),
                SAMPLE_BATCH_LIMIT.min(count)
            );
            let tick_unique: HashSet<&[u8]> = probes.iter().map(|p| p.name.as_slice()).collect();
            assert_eq!(tick_unique.len(), probes.len(), "duplicate probe within a single tick");
            for p in &probes {
                seen_in_sweep.insert(p.name.clone());
            }
            let observations = probe_batch(dir, &probes, &stop);
            let records = sample.apply_observations(1, &observations, |_| true);
            assert!(records.is_empty(), "idle count={count} emitted spurious records: {records:?}");
        }
        let sweep_elapsed = sweep_start.elapsed();
        assert_eq!(seen_in_sweep.len(), count, "sweep must cover every entry at count={count}");
        let per_tick_us = sweep_elapsed.as_micros() / u128::try_from(full_sweep_ticks).unwrap();
        eprintln!(
            "file_watch sample scaling: entries={count} batch={} ticks={full_sweep_ticks} sweep_us={} per_tick_us={per_tick_us}",
            SAMPLE_BATCH_LIMIT.min(count),
            sweep_elapsed.as_micros(),
        );

        // Modify the last entry in-place (different length guarantees change even on coarse mtime).
        let last_name = format!("f{:05}", count - 1);
        let last_path = dir.join(&last_name);
        fs::write(&last_path, "updated-content").unwrap();

        let mut delivered = Vec::new();
        let mut rm = Vec::new();
        for _ in 0..full_sweep_ticks {
            let probes = sample.plan_batch(&listing, &no_deferred, true, |_| false, SAMPLE_BATCH_LIMIT);
            assert!(probes.len() <= SAMPLE_BATCH_LIMIT.min(count));
            let observations = probe_batch(dir, &probes, &stop);
            let records = sample.apply_observations(1, &observations, |_| true);
            table.route(&records, Instant::now(), &mut delivered, &mut rm);
            if delivered.iter().any(|d| d.id == watch_id && d.action == Action::Changed) {
                break;
            }
        }
        assert!(
            delivered
                .iter()
                .any(|d| d.id == watch_id && d.action == Action::Changed && d.file == last_path.as_os_str().as_bytes()),
            "count={count}: failed to deliver in-place change within {full_sweep_ticks} bounded ticks"
        );
    }
}

#[test]
fn fair_cursor_visits_every_entry_without_starvation_under_churn() {
    let mut listing = Listing::from([
        (b"a".to_vec(), (1, 1)),
        (b"b".to_vec(), (1, 2)),
        (b"c".to_vec(), (1, 3)),
        (b"d".to_vec(), (1, 4)),
        (b"e".to_vec(), (1, 5)),
    ]);
    let mut cursor = FairCursor::default();
    let mut out = Vec::new();

    // Tick 1: a, b
    assert_eq!(cursor.select(&listing, 2, |_| true, &mut out), 2);
    assert_eq!(out.iter().map(|p| p.name.as_slice()).collect::<Vec<_>>(), vec![b"a", b"b"]);

    // Churn while cursor sits at "b": delete cursor key "b" and insert "aa" before it.
    listing.remove(b"b".as_slice());
    listing.insert(b"aa".to_vec(), (1, 10));

    // Tick 2 must continue forward past deleted "b" to "c", "d" (no restart, no starvation).
    out.clear();
    assert_eq!(cursor.select(&listing, 2, |_| true, &mut out), 2);
    assert_eq!(out.iter().map(|p| p.name.as_slice()).collect::<Vec<_>>(), vec![b"c", b"d"]);

    // Tick 3 wraps cleanly from "e" to "a" without duplicating keys.
    out.clear();
    assert_eq!(cursor.select(&listing, 2, |_| true, &mut out), 2);
    assert_eq!(out.iter().map(|p| p.name.as_slice()).collect::<Vec<_>>(), vec![b"e", b"a"]);

    // Tick 4 picks up newly inserted "aa" and advances to "c".
    out.clear();
    assert_eq!(cursor.select(&listing, 2, |_| true, &mut out), 2);
    assert_eq!(out.iter().map(|p| p.name.as_slice()).collect::<Vec<_>>(), vec![b"aa".as_slice(), b"c".as_slice()]);

    // All entries covered by direct child FDs still cap inspection work at budget.
    let wide = synthetic_listing(10_000);
    let mut wide_cursor = FairCursor::default();
    out.clear();
    let inspected = wide_cursor.select(&wide, SAMPLE_BATCH_LIMIT, |_| false, &mut out);
    assert_eq!(inspected, SAMPLE_BATCH_LIMIT);
    assert!(out.is_empty());
}

#[test]
fn descriptor_pressure_policy_and_deferred_explicit_fairness() {
    assert_eq!(cover_plan(false, 1, 1, 0), CoverPlan::DirectChildren);
    assert_eq!(cover_plan(false, CHILD_LIMIT, CHILD_LIMIT, 0), CoverPlan::DirectChildren);
    assert_eq!(cover_plan(false, CHILD_LIMIT + 1, CHILD_LIMIT + 1, 0), CoverPlan::Sample);
    assert_eq!(cover_plan(false, 16, 16, TOTAL_DIR_CHILD_LIMIT - 8), CoverPlan::Sample);
    assert_eq!(cover_plan(true, 1, 1, 0), CoverPlan::Sample);

    assert!(is_fd_pressure(&io::Error::from_raw_os_error(libc::EMFILE)));
    assert!(is_fd_pressure(&io::Error::from_raw_os_error(libc::ENFILE)));
    assert!(!is_fd_pressure(&io::Error::from_raw_os_error(libc::ENOENT)));
    assert!(!is_fd_pressure(&io::Error::from_raw_os_error(libc::EACCES)));

    let fresh = Sample::new(42);
    assert_eq!(fresh.generation(), 42);

    // 1 deferred explicit file in a 10,000-entry dir with no directory watch probes only 1 entry.
    let listing = synthetic_listing(10_000);
    let mut deferred = BTreeSet::from([b"f09999".to_vec()]);
    let mut sample = Sample::with_since(7, UNIX_EPOCH);
    assert_eq!(sample.generation(), 7);
    let probes = sample.plan_batch(&listing, &deferred, false, |_| false, SAMPLE_BATCH_LIMIT);
    assert_eq!(probes.len(), 1);
    assert_eq!(probes[0].name, b"f09999");

    // 200 deferred explicit files + directory watch share a bounded budget fairly without duplicates or starvation.
    for i in 0..200 {
        deferred.insert(format!("f{i:05}").into_bytes());
    }
    let mut explicit_seen = HashSet::new();
    let mut non_explicit_seen = HashSet::new();
    for _ in 0..4 {
        let probes = sample.plan_batch(&listing, &deferred, true, |_| false, 128);
        assert!(probes.len() <= 128);
        let unique: HashSet<&[u8]> = probes.iter().map(|p| p.name.as_slice()).collect();
        assert_eq!(unique.len(), probes.len(), "no duplicate probes within one tick");
        for p in &probes {
            if deferred.contains(&p.name) {
                explicit_seen.insert(p.name.clone());
            } else {
                non_explicit_seen.insert(p.name.clone());
            }
        }
    }
    assert_eq!(explicit_seen.len(), deferred.len(), "all 201 deferred files visited within 4 ticks");
    assert!(!non_explicit_seen.is_empty(), "directory sweep must make forward progress alongside deferred files");

    // Budget = 1 with both directory watch and deferred file must never starve directory entries.
    let tiny = Listing::from([(b"a".to_vec(), (1, 1)), (b"b".to_vec(), (1, 2)), (b"c".to_vec(), (1, 3))]);
    let tiny_deferred = BTreeSet::from([b"a".to_vec()]);
    let mut tiny_sample = Sample::with_since(8, UNIX_EPOCH);
    let mut visited = HashSet::new();
    for _ in 0..3 {
        let probes = tiny_sample.plan_batch(&tiny, &tiny_deferred, true, |_| false, 1);
        assert_eq!(probes.len(), 1);
        visited.insert(probes[0].name.clone());
    }
    assert_eq!(visited.len(), 3);
}

#[test]
fn probe_batch_never_follows_symlinks_and_detects_regular_modifications_and_attribs() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let outside = tempfile::tempdir().unwrap();
    let outside_target = outside.path().join("target.txt");
    fs::write(&outside_target, "initial").unwrap();

    let regular = dir.join("reg.txt");
    fs::write(&regular, "v1").unwrap();
    symlink(&outside_target, dir.join("link.txt")).unwrap();
    symlink(outside.path().join("missing.txt"), dir.join("dangling.txt")).unwrap();
    fs::create_dir(dir.join("subdir")).unwrap();

    let listing = read_listing(dir);
    let stop = AtomicBool::new(false);
    let mut sample = Sample::with_since(1, host::clock() + Duration::from_mins(1));
    let probes = sample.plan_batch(&listing, &BTreeSet::new(), true, |_| false, SAMPLE_BATCH_LIMIT);
    let obs = probe_batch(dir, &probes, &stop);
    let by_name: HashMap<&[u8], &Observation> = obs.iter().map(|(n, o)| (n.as_slice(), o)).collect();
    assert!(matches!(by_name[b"reg.txt".as_slice()], Observation::Regular(_)));
    assert_eq!(by_name[b"link.txt".as_slice()], &Observation::Skip);
    assert_eq!(by_name[b"dangling.txt".as_slice()], &Observation::Skip);
    assert_eq!(by_name[b"subdir".as_slice()], &Observation::Skip);
    assert!(sample.apply_observations(1, &obs, |_| true).is_empty());

    // Editing the symlink target must produce zero events; editing & chmodding regular file must report both.
    fs::write(&outside_target, "mutated-outside-target").unwrap();
    fs::write(&regular, "v2-longer").unwrap();
    fs::set_permissions(&regular, fs::Permissions::from_mode(0o600)).unwrap();

    let obs2 = probe_batch(dir, &probes, &stop);
    let records = sample.apply_observations(1, &obs2, |_| true);
    assert_eq!(records.len(), 1);
    assert_eq!(records[0].name, b"reg.txt");
    assert_ne!(records[0].mask & IN_MODIFY, 0);
    assert_ne!(records[0].mask & IN_ATTRIB, 0);

    // Stop signal aborts probing immediately without running further lstats.
    stop.store(true, Ordering::Release);
    assert!(probe_batch(dir, &probes, &stop).is_empty());
}

#[test]
fn atomic_replacement_rename_and_revoke_preserve_watch_and_sample_guarantees() {
    let mut table = Table::default();
    let dir_id = table.add(
        1,
        10,
        request_mask(true, true),
        Spec { target: Target::Directory(b"/d".to_vec()), change: true, attributes: true, client: Client::Callback },
    );
    let file_id = table.add(
        2,
        10,
        request_mask(true, true),
        Spec {
            target: Target::File { dir: b"/d".to_vec(), name: b"f".to_vec() },
            change: true,
            attributes: true,
            client: Client::Callback,
        },
    );

    let t0 = UNIX_EPOCH + Duration::from_secs(100);
    let mut sample = Sample::with_since(1, t0);
    let before = Listing::from([(b"f".to_vec(), (1, 1)), (b"tmp".to_vec(), (1, 2))]);
    // Baseline stamp for "f" (inode 1) before registration time.
    let initial = sample.apply_observations(
        10,
        &[(b"f".to_vec(), Observation::Regular(synthetic_stamp((1, 1), 50, 4)))],
        |_| true,
    );
    assert!(initial.is_empty());

    // Atomic replacement tmp -> f: paired rename keeps file watch alive, forget_stale clears old inode stamp.
    let after = Listing::from([(b"f".to_vec(), (1, 2))]);
    let mut changes = Changes::default();
    changes.compare(10, &before, &after);
    let mut records = Vec::new();
    changes.emit(&mut records);
    sample.forget_stale(&after);

    let mut out = Vec::new();
    let mut rm = Vec::new();
    table.route(&records, Instant::now(), &mut out, &mut rm);
    assert!(table.valid(file_id) && table.valid(dir_id));
    assert!(out.iter().any(|d| d.id == file_id && d.action == Action::Renamed));

    // Subsequent in-place write to replaced "f" (inode 2) is detected by Sample after forget_stale.
    let post_replace = sample.apply_observations(
        10,
        &[(b"f".to_vec(), Observation::Regular(synthetic_stamp((1, 2), 110, 9)))],
        |_| true,
    );
    out.clear();
    table.route(&post_replace, Instant::now(), &mut out, &mut rm);
    assert!(out.iter().any(|d| d.id == file_id && d.action == Action::Changed));
    assert!(out.iter().any(|d| d.id == dir_id && d.action == Action::Changed));

    // Non-backup rename stops file watch while directory watch continues; revoke stops dir without false delete.
    let moved = Listing::from([(b"moved".to_vec(), (1, 2))]);
    let mut changes = Changes::default();
    changes.compare(10, &after, &moved);
    records.clear();
    changes.emit(&mut records);
    sample.forget_stale(&moved);
    out.clear();
    table.route(&records, Instant::now(), &mut out, &mut rm);
    assert!(!table.valid(file_id));
    assert!(table.valid(dir_id));
    assert_eq!(
        out.iter().filter(|d| d.id == file_id).map(|d| d.action).collect::<Vec<_>>(),
        vec![Action::Renamed, Action::Stopped]
    );

    // Revoke (IN_UNMOUNT) emits Stopped without Deleted; delete-self emits Deleted then Stopped.
    out.clear();
    table.route(&[Record { wd: 10, mask: IN_UNMOUNT, cookie: 0, name: Vec::new() }], Instant::now(), &mut out, &mut rm);
    assert!(!table.valid(dir_id));
    assert_eq!(out.iter().map(|d| d.action).collect::<Vec<_>>(), vec![Action::Stopped]);
    assert_eq!(rm, vec![10]);

    // Also confirm IN_DELETE_SELF on a fresh watch still emits Deleted + Stopped.
    let dir_id2 = table.add(
        3,
        11,
        request_mask(true, false),
        Spec { target: Target::Directory(b"/d2".to_vec()), change: true, attributes: false, client: Client::Callback },
    );
    out.clear();
    rm.clear();
    table.route(
        &[Record { wd: 11, mask: IN_DELETE_SELF, cookie: 0, name: Vec::new() }],
        Instant::now(),
        &mut out,
        &mut rm,
    );
    assert!(!table.valid(dir_id2));
    assert_eq!(out.iter().map(|d| d.action).collect::<Vec<_>>(), vec![Action::Deleted, Action::Stopped]);
}

#[test]
fn adaptive_idle_pacer_backs_off_when_quiet_and_wakes_on_activity() {
    let listing = synthetic_listing(10_000);
    let no_deferred = BTreeSet::new();
    let mut sample = Sample::with_since(1, UNIX_EPOCH + Duration::from_secs(100));

    // Active rotation covers 10,000 entries in 8 ticks (2.0 s at 250 ms/tick <= 2.5 s target).
    let active_sweep_ticks = 10_000usize.div_ceil(SAMPLE_BATCH_LIMIT);
    assert_eq!(active_sweep_ticks, 8);
    assert_eq!(sample.stride(), 1);

    // Run 16 quiet batches (2 full sweeps) at stride 1 -> backs off to stride 2.
    for _ in 0..16 {
        let probes = sample.plan_tick(&listing, &no_deferred, true, |_| false, SAMPLE_BATCH_LIMIT);
        assert_eq!(probes.len(), SAMPLE_BATCH_LIMIT);
        let quiet: Vec<_> = probes
            .iter()
            .map(|p| (p.name.clone(), Observation::Regular(synthetic_stamp(p.identity, 50, 1))))
            .collect();
        assert!(sample.apply_observations(1, &quiet, |_| true).is_empty());
    }
    assert_eq!(sample.stride(), 2);

    // At stride 2, every other tick is skipped with zero probe work until 16 more quiet batches reach stride 4.
    let mut active_batches = 0usize;
    let mut skipped = 0usize;
    while sample.stride() < MAX_IDLE_STRIDE {
        let probes = sample.plan_tick(&listing, &no_deferred, true, |_| false, SAMPLE_BATCH_LIMIT);
        if probes.is_empty() {
            skipped += 1;
        } else {
            active_batches += 1;
            let quiet: Vec<_> = probes
                .iter()
                .map(|p| (p.name.clone(), Observation::Regular(synthetic_stamp(p.identity, 50, 1))))
                .collect();
            assert!(sample.apply_observations(1, &quiet, |_| true).is_empty());
        }
    }
    assert_eq!(active_batches, 16);
    assert!(skipped >= 15);
    assert_eq!(sample.stride(), MAX_IDLE_STRIDE);

    // At MAX_IDLE_STRIDE (4), 3 of 4 ticks skip cleanly and 1 probes.
    let mut active_in_window = 0usize;
    for _ in 0..8 {
        let probes = sample.plan_tick(&listing, &no_deferred, true, |_| false, SAMPLE_BATCH_LIMIT);
        if !probes.is_empty() {
            active_in_window += 1;
        }
    }
    assert_eq!(active_in_window, 2);

    // An observed change wakes stride back to 1 immediately.
    let records = sample.apply_observations(
        1,
        &[(b"f00000".to_vec(), Observation::Regular(synthetic_stamp((1, 1), 120, 99)))],
        |_| true,
    );
    assert_eq!(records.len(), 1);
    assert_eq!(sample.stride(), 1);
    assert!(!sample.plan_tick(&listing, &no_deferred, true, |_| false, SAMPLE_BATCH_LIMIT).is_empty());

    // Structural directory activity (forget_stale) also resets a backed-off pacer to stride 1.
    for _ in 0..16 {
        let probes = sample.plan_tick(&listing, &no_deferred, true, |_| false, SAMPLE_BATCH_LIMIT);
        assert!(!probes.is_empty());
        let quiet: Vec<_> = probes
            .iter()
            .map(|p| {
                let stamp = if p.name == b"f00000" {
                    synthetic_stamp(p.identity, 120, 99)
                } else {
                    synthetic_stamp(p.identity, 50, 1)
                };
                (p.name.clone(), Observation::Regular(stamp))
            })
            .collect();
        assert!(sample.apply_observations(1, &quiet, |_| true).is_empty());
    }
    assert_eq!(sample.stride(), 2);
    sample.forget_stale(&listing);
    assert_eq!(sample.stride(), 1);
}

#[test]
fn refresh_retry_recovers_after_temporary_pressure_and_bounds_persistent_pressure() {
    let mut retry = RefreshRetry::default();
    assert!(!retry.is_pending());
    assert!(!retry.on_timer_tick());

    // Initial EMFILE arms retry for the next timer tick; event bursts do not consume timer attempts.
    assert_eq!(retry.on_pressure(false), RefreshRetryOutcome::Scheduled);
    assert!(retry.is_pending());
    for _ in 0..32 {
        assert_eq!(retry.on_pressure(false), RefreshRetryOutcome::Scheduled);
    }
    assert!(retry.on_timer_tick(), "first timer tick after temporary pressure must retry immediately");
    retry.clear();
    assert!(!retry.is_pending());
    assert!(!retry.on_timer_tick());

    // Persistent pressure backs off exponentially (1 -> 2 -> 4 -> 8) and stops after MAX_REFRESH_RETRIES.
    assert_eq!(retry.on_pressure(false), RefreshRetryOutcome::Scheduled);
    let mut due_ticks = Vec::new();
    let mut exhausted = false;
    for tick in 1..=200u32 {
        if retry.on_timer_tick() {
            due_ticks.push(tick);
            if retry.on_pressure(true) == RefreshRetryOutcome::Exhausted {
                exhausted = true;
                break;
            }
        }
    }
    assert!(exhausted, "persistent EMFILE must eventually yield Exhausted");
    assert!(!retry.is_pending());
    assert_eq!(u32::try_from(due_ticks.len()).unwrap(), MAX_REFRESH_RETRIES);
    // Ticks 1 (+1), 3 (+2), 7 (+4), 15 (+8), 23 (+8)...
    assert_eq!(&due_ticks[..5], &[1, 3, 7, 15, 23]);
}

#[test]
fn the_watcher_leaves_half_the_descriptors_to_the_process() {
    assert_eq!(super::share(Some(256)), 128);
    assert_eq!(super::share(Some(1)), 0);
    assert_eq!(super::share(None), usize::MAX);
}
