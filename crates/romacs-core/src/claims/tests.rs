//! What a search over few turns and keys (`model`) cannot reach: the
//! largest ids, and thousands of keys.
use super::*;

fn assert_invariants(claims: &Claims) {
    let mut expected_held = BTreeSet::new();
    let mut expected_wait = BTreeSet::new();
    for (&key, claim) in &claims.held {
        expected_held.insert((claim.holder, key));
        let mut seen = BTreeSet::new();
        for &queued in &claim.queued {
            assert_ne!(queued, claim.holder);
            assert!(seen.insert(queued));
            expected_wait.insert((queued, key));
        }
    }
    assert_eq!(claims.held_by, expected_held);
    assert_eq!(claims.waiting_on, expected_wait);
}

#[test]
fn release_hands_off_multiple_keys_in_sorted_order() {
    let min_buf = ClaimKey::Buffer(BufferId(0));
    let max_out = ClaimKey::Output {
        device: u64::MAX,
        inode: u64::MAX,
    };
    let keys = [max_out, ClaimKey::File(7), ClaimKey::Feature(3), min_buf];
    let max_turn = TurnId(u64::MAX);
    let mut claims = Claims::default();
    for key in keys {
        assert_eq!(claims.claim(key, max_turn), Ok(()));
    }
    assert!(claims.claim(keys[0], TurnId(2)).is_err());
    assert!(claims.claim(keys[1], TurnId(3)).is_err());
    assert!(claims.claim(keys[2], TurnId(2)).is_err());
    assert!(claims.claim(keys[3], TurnId(4)).is_err());
    assert_invariants(&claims);

    assert_eq!(
        claims.release(max_turn),
        vec![
            (min_buf, TurnId(4)),
            (ClaimKey::Feature(3), TurnId(2)),
            (ClaimKey::File(7), TurnId(3)),
            (max_out, TurnId(2)),
        ]
    );
    assert_invariants(&claims);
    for turn in [2, 3, 4] {
        assert_eq!(claims.release(TurnId(turn)), []);
    }
    assert_invariants(&claims);
    assert!(claims.is_empty());
}

#[test]
fn large_unrelated_keys_stay_indexed_for_release_withdraw_and_cycle() {
    const K: u64 = 4_096;
    let mut claims = Claims::default();
    for i in 0..K {
        assert!(claims.grant(ClaimKey::Buffer(BufferId(i)), TurnId(i + 1)));
    }
    let (ka, kb) = (ClaimKey::Buffer(BufferId(K)), ClaimKey::Buffer(BufferId(K + 1)));
    let (ta, tb, tail) = (TurnId(K + 1), TurnId(K + 2), TurnId(K + 3));
    assert!(claims.grant(ka, ta) && claims.grant(kb, tb));
    assert!(claims.claim(kb, ta).is_err() && claims.claim(ka, tb).is_err());
    assert!(claims.claim(ka, tail).is_err());
    for _ in 0..200 {
        assert_eq!(claims.cycle(tail), None);
        assert_eq!(claims.cycle(ta), Some(vec![(ta, kb), (tb, ka)]));
        let peer = TurnId(K + 10);
        assert!(claims.claim(ClaimKey::Buffer(BufferId(0)), peer).is_err());
        assert!(claims.claim(ClaimKey::Buffer(BufferId(0)), peer).is_err());
        claims.withdraw(peer);
        assert!(claims.grant(ClaimKey::Buffer(BufferId(K + 2)), peer));
        assert_eq!(claims.release(peer), []);
    }
    for i in 0..K {
        assert_eq!(claims.release(TurnId(i + 1)), []);
    }
    for turn in [tail, ta, tb] {
        let _ = claims.release(turn);
    }
    assert_invariants(&claims);
    assert!(claims.is_empty());
}
