//! A walk over the Lisp values a buffer holds, for tests: the reference
//! the counted handles are checked against. The VM roots a value while a
//! copy of it lives (its handle counts clones and drops), so production
//! walks nothing; the test below holds the counts to this walk.

use rustc_hash::FxHashSet;

/// The nodes a walk has met, by address: one shared between versions is
/// walked once.
#[derive(Default)]
pub(crate) struct Seen(FxHashSet<usize>);

impl Seen {
    /// Whether the node at P is new to the walk; it is not, after.
    pub(crate) fn first<T: ?Sized>(&mut self, p: *const T) -> bool {
        self.0.insert(p.cast::<()>().addr())
    }
}

mod tests {
    use super::Seen;
    use crate::buffer::Buffer;
    use crate::ops::{Insert, Op, PropEdit};
    use crate::props::{Key, PropSet, Typed, Value};
    use crate::recode::Recode;
    use crate::text::{BytePiece, Piece, Text, TextPiece};
    use std::cell::{Cell, RefCell};

    const KEY: Key = Key(1);
    const HANDLES: usize = 1_000;

    thread_local! {
        /// Live copies of each handle on this thread.
        static COUNTS: RefCell<Vec<i64>> = RefCell::new(vec![0; HANDLES]);
        /// Handle clones on this thread.
        static CLONES: Cell<usize> = const { Cell::new(0) };
    }

    /// A counted handle, as the VM's: making or cloning one adds a live
    /// copy, dropping one takes it away.
    #[derive(Debug, PartialEq)]
    struct H(u32);

    fn bump(id: u32, by: i64) {
        COUNTS.with(|c| c.borrow_mut()[id as usize] += by);
    }

    fn count(id: u32) -> i64 {
        COUNTS.with(|c| c.borrow()[id as usize])
    }

    fn clones() -> usize {
        CLONES.with(Cell::get)
    }

    /// Each handle's live copies, by the counts.
    fn counts() -> Vec<i64> {
        COUNTS.with(|c| c.borrow().clone())
    }

    impl H {
        fn new(id: u32) -> Self {
            bump(id, 1);
            H(id)
        }
    }

    impl Clone for H {
        fn clone(&self) -> Self {
            CLONES.with(|c| c.set(c.get() + 1));
            H::new(self.0)
        }
    }

    impl Drop for H {
        fn drop(&mut self) {
            bump(self.0, -1);
        }
    }

    impl Value for H {
        fn is_nil(&self) -> bool {
            false
        }
    }

    fn set(id: u32) -> PropSet<H> {
        PropSet::default().put(KEY, &H::new(id), &Typed::None)
    }

    #[test]
    fn a_pair_summary_neither_clones_handles_nor_keeps_replaced_sets() {
        use crate::props::Prop;
        use crate::runs::Runs;

        let tagged = |id: u32| PropSet::from_distinct([
            Prop { key: KEY, value: H::new(id % 2), typed: Typed::None },
            Prop { key: Key(3), value: H::new(10 + id), typed: Typed::None },
        ]);
        let before = clones();
        let mut runs = Runs::from_coalesced((0..65).map(|id| (1, tagged(id))));
        let mut cache = crate::runs::Samples::default();
        for (i, id) in (0..65).enumerate() {
            let snapshot = (i % 2 == 0).then(|| runs.clone());
            assert!(runs.map_changed(i..i + 1, |_, _| tagged(id + 100)));
            drop(snapshot);
            assert_eq!(count(10 + id), 0, "old tag at {i}");
            let samples = cache.in_range(&runs, 0..65, [KEY, Key(2)], &mut 128).expect("two pairs");
            assert_eq!(samples.len(), 2);
            assert_eq!(clones(), before);
        }
        drop(runs);
        assert!(counts().iter().all(|&n| n == 0));
        drop(cache);
    }

    /// How often a walk of BUFFERS meets each handle: its copies they hold.
    fn walked<'a>(buffers: impl Iterator<Item = &'a Buffer<H>>) -> Vec<i64> {
        let (mut nodes, mut sets, mut met) = (Seen::default(), Seen::default(), vec![0; HANDLES]);
        for buffer in buffers {
            buffer.props.walk_new(&mut nodes, &mut |set: &PropSet<H>| {
                if !set.shared().is_some_and(|p| sets.first(p)) { return; }
                for prop in set.props() {
                    met[prop.value.0 as usize] += 1;
                }
            });
        }
        met
    }

    /// A deterministic stream of numbers below N.
    fn stream(seed: u64) -> impl FnMut(usize) -> usize {
        let mut s = seed;
        move |n| {
            s = s.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
            usize::try_from(s >> 33).unwrap_or(0) % n
        }
    }

    /// A random edit of TEXT: ranges on character boundaries, recodes among
    /// them.
    fn random_op(next: &mut impl FnMut(usize) -> usize, text: &Text) -> Op<H> {
        let len = text.len_bytes();
        let boundary = |mut p: usize| {
            while !text.is_boundary(p) {
                p += 1;
            }
            p
        };
        let id = u32::try_from(next(40)).unwrap_or(0);
        let a = boundary(next(len.max(1)).min(len));
        let b = boundary((a + 1 + next(8)).min(len));
        let (range, value) = (a..b, H::new(id));
        match next(5) {
            0 => Op::Props {
                range,
                edit: PropEdit::Put {
                    key: KEY,
                    value,
                    typed: Typed::None,
                },
            },
            1 => Op::Props {
                range,
                edit: PropEdit::Set {
                    runs: vec![(b - a, set(id))].into(),
                },
            },
            2 => {
                let piece: Piece = if text.is_multibyte() {
                    TextPiece::plain("yé").into()
                } else {
                    BytePiece::octets(b"y\xe9").into()
                };
                Op::Insert(Insert {
                    at: a,
                    props: vec![(piece.len(), set(id))].into(),
                    piece,
                    before_markers: false,
                    moves_point: false,
                })
            }
            3 => Op::Delete { range, keep: false },
            _ => Op::SetMultibyte([Recode::Unibyte, Recode::Decode, Recode::Raw][next(3)]),
        }
    }

    fn apply(b: &mut Buffer<H>, op: Op<H>) {
        let mut place = b.whole();
        let shown = format!("{op:?}");
        if let Err(e) = b.apply(op, &mut place) { panic!("{shown}: {e:?}"); }
    }

    /// Each handle's count is the copies the walk finds, after every op,
    /// through edits, recodes and snapshots, some of them edited; and with
    /// everything gone, exactly zero.
    #[test]
    fn counted_handles_keep_live_exactly_what_the_buffers_hold() {
        let mut head = Buffer::new(&TextPiece::plain(&"x".repeat(64)));
        let mut snaps: Vec<Buffer<H>> = Vec::new();
        let mut next = stream(11);
        for step in 0..3_000 {
            match next(10) {
                0 => snaps.push(head.clone()),
                1 if !snaps.is_empty() => drop(snaps.swap_remove(next(snaps.len()))),
                2 if !snaps.is_empty() => {
                    let k = next(snaps.len());
                    let op = random_op(&mut next, snaps[k].text());
                    apply(&mut snaps[k], op);
                }
                _ => {
                    let op = random_op(&mut next, head.text());
                    apply(&mut head, op);
                }
            }
            assert_eq!(walked(snaps.iter().chain([&head])), counts(), "step {step}");
        }
        drop((head, snaps));
        assert!(counts().iter().all(|&n| n == 0));
    }

    /// A snapshot clones no handle, and a put under a held one only the
    /// value it puts, whatever the text's runs.
    #[test]
    fn a_handle_is_cloned_only_when_a_set_is_made() {
        let mut b = Buffer::new(&TextPiece::plain(&"x".repeat(20_000)));
        for at in (0..20_000).step_by(2) {
            let runs = vec![(1, set(u32::try_from(at % 900).unwrap_or(0)))].into();
            apply(&mut b, Op::Props { range: at..at + 1, edit: PropEdit::Set { runs } });
        }
        let before = clones();
        let snap = b.clone();
        assert_eq!(clones(), before, "a snapshot");
        let edit = PropEdit::Put { key: Key(2), value: H::new(901), typed: Typed::None };
        apply(&mut b, Op::Props { range: 4_000..4_001, edit });
        assert!(clones() - before <= 2, "{} for one put", clones() - before);
        drop(snap);
    }
}
