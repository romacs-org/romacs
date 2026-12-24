//! Every state `Claims` can reach with a few turns and keys, checked against
//! the shortest description of what it means: each key has a line of turns,
//! the first of them its holder. The search follows the code's own calls
//! until they reach no new state, so it covers call sequences of any length.
use super::*;

/// Three turns can wait in a ring, and a turn can wait on a ring it is not in.
const TURNS: u64 = 3;
/// One key of each kind the queries tell apart.
const KEYS: [ClaimKey; 3] = [ClaimKey::Buffer(BufferId(1)), ClaimKey::File(0), ClaimKey::Output { device: 0, inode: 0 }];

/// The turns in line for each key that has any, its holder first.
type Lines = BTreeMap<ClaimKey, Vec<TurnId>>;

#[derive(Clone, Copy, Debug)]
enum Call {
    Claim(ClaimKey, TurnId),
    Grant(ClaimKey, TurnId),
    ReleaseKey(ClaimKey, TurnId),
    Release(TurnId),
    Withdraw(TurnId),
}

/// What a call answers, in one type for the code and the model.
#[derive(Debug, PartialEq)]
enum Answer {
    Claimed(Result<(), Busy>),
    Granted(bool),
    Next(Option<TurnId>),
    Handed(Vec<(ClaimKey, TurnId)>),
    Nothing,
}

fn calls() -> Vec<Call> {
    let mut calls = Vec::new();
    for turn in (1..=TURNS).map(TurnId) {
        calls.extend([Call::Release(turn), Call::Withdraw(turn)]);
        for key in KEYS {
            calls.extend([Call::Claim(key, turn), Call::Grant(key, turn), Call::ReleaseKey(key, turn)]);
        }
    }
    calls
}

fn run(claims: &mut Claims, call: Call) -> Answer {
    match call {
        Call::Claim(key, turn) => Answer::Claimed(claims.claim(key, turn)),
        Call::Grant(key, turn) => Answer::Granted(claims.grant(key, turn)),
        Call::ReleaseKey(key, turn) => Answer::Next(claims.release_key(key, turn)),
        Call::Release(turn) => Answer::Handed(claims.release(turn)),
        Call::Withdraw(turn) => {
            claims.withdraw(turn);
            Answer::Nothing
        }
    }
}

/// CALL on LINES: what each call means.
fn mean(lines: &mut Lines, call: Call) -> Answer {
    let answer = match call {
        Call::Claim(key, turn) => {
            let line = lines.entry(key).or_default();
            if !line.contains(&turn) { line.push(turn); }
            Answer::Claimed(if line[0] == turn { Ok(()) } else { Err(Busy { holder: line[0] }) })
        }
        Call::Grant(key, turn) => {
            let line = lines.entry(key).or_default();
            if line.is_empty() { line.push(turn); }
            Answer::Granted(line[0] == turn)
        }
        Call::ReleaseKey(key, turn) => Answer::Next(leave(lines, key, turn)),
        Call::Release(turn) => {
            withdraw(lines, turn);
            let held: Vec<_> = lines.iter().filter(|(_, line)| line[0] == turn).map(|(&key, _)| key).collect();
            Answer::Handed(held.into_iter().filter_map(|key| Some((key, leave(lines, key, turn)?))).collect())
        }
        Call::Withdraw(turn) => {
            withdraw(lines, turn);
            Answer::Nothing
        }
    };
    lines.retain(|_, line| !line.is_empty());
    answer
}

/// The holder TURN leaves KEY's line: who holds it next.
fn leave(lines: &mut Lines, key: ClaimKey, turn: TurnId) -> Option<TurnId> {
    let line = lines.get_mut(&key).filter(|line| line.first() == Some(&turn))?;
    line.remove(0);
    line.first().copied()
}

fn withdraw(lines: &mut Lines, turn: TurnId) {
    for line in lines.values_mut() {
        let holder = line[0];
        line.retain(|&queued| queued == holder || queued != turn);
    }
}

/// CLAIMS as lines, its two indexes checked to say the same.
fn lines(claims: &Claims) -> Lines {
    let lines: Lines = claims.held.iter()
        .map(|(&key, claim)| (key, std::iter::once(claim.holder).chain(claim.queued.iter().copied()).collect()))
        .collect();
    let indexed = |held: bool| lines.iter()
        .flat_map(|(&key, line)| line.iter().enumerate().filter(move |(at, _)| (*at == 0) == held).map(move |(_, &turn)| (turn, key)))
        .collect::<BTreeSet<_>>();
    assert_eq!((&claims.held_by, &claims.waiting_on), (&indexed(true), &indexed(false)), "{lines:?}");
    lines
}

/// The wait chain from TURN, each turn's smallest wanted key deciding, back to it.
fn cycle(lines: &Lines, turn: TurnId) -> Option<Vec<(TurnId, ClaimKey)>> {
    let mut chain = Vec::new();
    let mut at = turn;
    // A chain longer than there are turns goes round a cycle TURN is not in.
    for _ in 0..TURNS {
        let (&key, line) = lines.iter().find(|(_, line)| line[1..].contains(&at))?;
        chain.push((at, key));
        at = line[0];
        if at == turn { return Some(chain); }
    }
    None
}

fn queries(claims: &Claims, lines: &Lines) {
    for key in KEYS {
        assert_eq!(claims.holder(key), lines.get(&key).map(|line| line[0]));
    }
    for turn in (1..=TURNS).map(TurnId) {
        assert_eq!(claims.cycle(turn), cycle(lines, turn), "{turn:?} in {lines:?}");
    }
    assert_eq!(claims.is_empty(), lines.is_empty());
    assert_eq!(claims.has_outputs(), lines.contains_key(&KEYS[2]));
    let loading: Vec<_> = lines.get(&KEYS[1]).map(|line| (0, line[0])).into_iter().collect();
    assert_eq!(claims.loading_files().collect::<Vec<_>>(), loading);
}

#[test]
fn every_reachable_state_is_its_lines_of_turns() {
    let calls = calls();
    let mut seen = BTreeSet::from([Claims::default()]);
    let mut left = vec![Claims::default()];
    while let Some(before) = left.pop() {
        let meant = lines(&before);
        queries(&before, &meant);
        for &call in &calls {
            let (mut after, mut expected) = (before.clone(), meant.clone());
            assert_eq!(run(&mut after, call), mean(&mut expected, call), "{call:?} in {meant:?}");
            assert_eq!(lines(&after), expected, "{call:?} in {meant:?}");
            if !seen.contains(&after) {
                seen.insert(after.clone());
                left.push(after);
            }
        }
    }
    // A key's line is any ordered choice of the turns, 16 of three, and
    // each key's is independent: the search missed none.
    assert_eq!(seen.len(), 16 * 16 * 16);
}

/// What turns do between waits. One that waits does nothing until it is
/// handed the key or gives up (`Withdraw`: a quit, or its call's deadline).
fn moves(claims: &Claims) -> Vec<Call> {
    let waits = |turn| next_for_turn(&claims.waiting_on, turn).is_some();
    calls().into_iter().filter(|&call| match call {
        Call::Withdraw(turn) => waits(turn),
        Call::Claim(key, turn) => !waits(turn) && claims.holder(key).is_some_and(|holder| holder != turn),
        Call::Grant(_, turn) | Call::ReleaseKey(_, turn) | Call::Release(turn) => !waits(turn),
    }).collect()
}

/// `Claims::queue` on LINES: TURN gets in line, and the youngest of a ring
/// that closes leaves every line it waits in.
fn mean_wait(lines: &mut Lines, key: ClaimKey, turn: TurnId) -> Queued {
    mean(lines, Call::Claim(key, turn));
    let Some((youngest, wanted)) = cycle(lines, turn).and_then(|ring| ring.into_iter().max()) else {
        return Queued::Waits;
    };
    withdraw(lines, youngest);
    if youngest == turn { Queued::Refused } else { Queued::Breaks(youngest, wanted) }
}

/// However turns write, wait, quit and end, some turn can always go on: no
/// ring of them waits on each other. The youngest of one a wait would close
/// leaves the line, and waits for nothing: it wakes to fail its write.
#[test]
fn turns_never_all_wait_on_each_other() {
    let mut seen = BTreeSet::from([Claims::default()]);
    let mut left = vec![Claims::default()];
    let mut broken = 0;
    while let Some(before) = left.pop() {
        for call in moves(&before) {
            let mut after = before.clone();
            if let Call::Claim(key, turn) = call {
                let mut expected = lines(&before);
                let answer = after.queue(key, turn);
                assert_eq!(answer, mean_wait(&mut expected, key, turn), "{call:?} in {before:?}");
                assert_eq!(lines(&after), expected, "{call:?} in {before:?}");
                broken += usize::from(answer != Queued::Waits);
            } else {
                run(&mut after, call);
            }
            for turn in (1..=TURNS).map(TurnId) {
                assert_eq!(after.cycle(turn), None, "{call:?} in {before:?}");
            }
            if !seen.contains(&after) {
                seen.insert(after.clone());
                left.push(after);
            }
        }
    }
    assert!(broken > 0, "no wait ever closed a ring");
}
