//! A text: one version of what every buffer sharing it sees (an indirect
//! buffer shares its base's). A clone is a snapshot (O(1)); edits are
//! [`Op`]s applied through [`Buffer::apply`], each making the next version.

use crate::anchors::{AnchorId, Anchors, Bias, parked_ids};
use crate::apply::Delta;
use crate::internal::Unheld;
use crate::ops::{Insert, Op};
use crate::overlays::{OverlayId, Overlays};
use crate::props::{self, Key, PropSet, Value};
use crate::runs::Runs;
use crate::text::{BytePiece, Piece, Text, TextPiece};
use std::ops::Range;
use std::sync::Arc;

/// The longest text, in bytes: the anchor and overlay trees hold positions
/// as `u32`, and keep `u32::MAX` for none. An edit past it is refused
/// (`Error::TooLong`); widening waits for a real file that needs it.
pub const MAX_LEN: usize = u32::MAX as usize - 1;

#[cfg(test)]
thread_local! {
    /// A lower limit a test sets, so no test builds a 4 GiB text.
    pub(crate) static TEST_MAX_LEN: std::cell::Cell<usize> = const { std::cell::Cell::new(MAX_LEN) };
}

/// The longest text an edit may leave.
fn max_len() -> usize {
    #[cfg(test)]
    return TEST_MAX_LEN.with(std::cell::Cell::get);
    #[cfg(not(test))]
    MAX_LEN
}

/// Why an op was refused. Nothing changed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Error {
    /// A byte position outside the text or inside a character.
    Position(usize),
    /// A range outside the text, reversed, or off character boundaries.
    Range(Range<usize>),
    /// A marker or overlay the buffer does not hold.
    Unknown(AnchorId),
    /// Text the buffer cannot hold (a five-byte character).
    Unheld(Unheld),
    /// `set-buffer-multibyte` in a narrowed buffer (GNU signals an error).
    Narrowed,
    /// An edit that would make the text this long, past `MAX_LEN`.
    TooLong(usize),
    /// Non-ASCII text for a unibyte buffer, or octets above 127 for a
    /// multibyte one: the caller converts them first.
    Mode,
}

/// One Lisp buffer's place in a text: point and narrowing, plain byte
/// offsets the VM keeps and reads in place. An edit shifts the place it is
/// given; the places of the other buffers sharing the text are parked as
/// anchors ([`Buffer::park`]), as GNU keeps `pt_marker`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Place {
    pub point: usize,
    pub begv: usize,
    pub zv: usize,
}

impl Place {
    /// The whole of a text LEN bytes long, point at its start.
    #[must_use]
    pub fn whole(len: usize) -> Self {
        Self {
            point: 0,
            begv: 0,
            zv: len,
        }
    }

    /// The accessible part (narrowing), bytes.
    #[must_use]
    pub fn accessible(&self) -> Range<usize> {
        self.begv..self.zv
    }
}

/// One version of a text, shared by the buffers that show it.
#[derive(Clone)]
pub struct Buffer<V> {
    pub(crate) text: Text,
    pub(crate) props: Runs<PropSet<V>>,
    pub(crate) markers: Arc<Anchors>,
    pub(crate) overlays: Arc<Overlays>,
    pub(crate) version: u64,
}

impl<V: Value> Buffer<V> {
    /// A multibyte text holding PIECE, unmodified. PIECE is at most `MAX_LEN`
    /// bytes: the VM refuses a longer file before it makes one.
    #[must_use]
    pub fn new(piece: &TextPiece) -> Self {
        Self::from_text(Text::new(piece))
    }

    /// As in [`Self::new`], a unibyte text.
    #[must_use]
    pub fn unibyte(piece: &BytePiece) -> Self {
        Self::from_text(Text::unibyte(piece))
    }

    /// An unmodified buffer of TEXT, at most [`MAX_LEN`] bytes.
    #[must_use]
    pub fn from_text(text: Text) -> Self {
        let len = text.len_bytes();
        Self {
            text,
            props: Runs::new(len, PropSet::default()),
            markers: Arc::default(),
            overlays: Arc::default(),
            version: 0,
        }
    }

    #[must_use]
    #[inline]
    pub fn text(&self) -> &Text {
        &self.text
    }

    /// The underlying property runs.
    #[must_use]
    #[inline]
    pub fn props(&self) -> &Runs<PropSet<V>> {
        &self.props
    }

    /// Whether no byte in the buffer has any text property, in O(1).
    #[must_use]
    #[inline]
    pub fn props_is_empty(&self) -> bool {
        self.props.summary_mask() == 0
    }

    /// Borrow the property set at byte AT and its enclosing run, without cloning.
    #[must_use]
    #[inline]
    pub fn props_ref_at(&self, at: usize) -> Option<(&PropSet<V>, Range<usize>)> {
        self.props.at(at)
    }

    /// Whether any byte in the buffer carries KEY.
    #[must_use]
    #[inline]
    pub fn has_prop_key(&self, key: Key) -> bool {
        self.props.has_prop_key(key)
    }

    /// Put all PAIRS over RANGE in one pass; returns whether anything changed.
    pub fn put_props(&mut self, range: Range<usize>, pairs: &[(Key, V, props::Typed)]) -> bool {
        self.props.put_props(range, pairs)
    }

    /// Remove KEYS over RANGE; returns whether anything changed.
    pub fn remove_props(&mut self, range: Range<usize>, keys: &[Key]) -> bool {
        self.props.remove_props(range, keys)
    }

    /// Replace RANGE with a uniform property SET.
    pub fn set_prop_set(&mut self, range: Range<usize>, set: PropSet<V>) -> bool {
        self.props.set_prop_set(range, set)
    }

    /// Splice pre-built RUNS (whose length must equal `range.len()`) over RANGE.
    pub fn splice_props(&mut self, range: Range<usize>, runs: Runs<PropSet<V>>) {
        debug_assert_eq!(runs.len(), range.len());
        if range.is_empty() { return; }
        self.props.splice(range, runs);
    }

    /// Clear every property in the buffer in O(1).
    pub fn reset_props(&mut self) {
        if self.props_is_empty() { return; }
        self.props = Runs::new(self.text.len_bytes(), PropSet::default());
    }

    /// Map each property run over RANGE; returns whether anything changed.
    pub fn map_props_direct(&mut self, range: Range<usize>, f: impl FnMut(Range<usize>, &PropSet<V>) -> PropSet<V>) -> bool {
        self.props.map_changed(range, f)
    }

    /// The properties of the character at byte AT (empty past the end).
    #[must_use]
    pub fn props_at(&self, at: usize) -> PropSet<V> {
        self.props.at(at).map(|(p, _)| p.clone()).unwrap_or_default()
    }

    /// The property runs meeting RANGE.
    pub fn prop_runs(&self, range: Range<usize>) -> impl Iterator<Item = (Range<usize>, &PropSet<V>)> {
        self.props.iter(range)
    }

    #[must_use]
    pub fn markers(&self) -> &Anchors {
        &self.markers
    }

    #[must_use]
    pub fn overlays(&self) -> &Overlays {
        &self.overlays
    }

    /// Clear every overlay in the buffer in O(1).
    pub fn clear_overlays(&mut self) {
        if self.overlays.is_empty() { return; }
        self.overlays = Arc::default();
    }

    /// GNU's `overlays-in` for OWNER over RANGE: an empty overlay at its
    /// end counts only at the text's end, wherever the narrowing is.
    #[must_use]
    pub fn overlays_in(&self, owner: u32, range: Range<usize>) -> Vec<OverlayId> {
        let z = self.text.len_bytes();
        self.overlays.overlays_in(owner, range.start, range.end, z)
    }

    /// The whole text as a place: point at its start, not narrowed.
    #[must_use]
    pub fn whole(&self) -> Place {
        Place::whole(self.text.len_bytes())
    }

    /// Narrow PLACE to RANGE (`narrow-to-region`; the whole text widens),
    /// keeping point inside it.
    ///
    /// # Errors
    /// A range outside the text or off character boundaries.
    pub fn narrow(&self, place: &mut Place, range: Range<usize>) -> Result<(), Error> {
        self.check_range(&range)?;
        place.point = place.point.clamp(range.start, range.end);
        (place.begv, place.zv) = (range.start, range.end);
        Ok(())
    }

    /// Move PLACE's point to AT, kept inside its narrowing (`goto-char`).
    ///
    /// # Errors
    /// A position outside the text or inside a character.
    pub fn goto(&self, place: &mut Place, at: usize) -> Result<(), Error> {
        self.check_pos(at)?;
        place.point = at.clamp(place.begv, place.zv);
        Ok(())
    }

    /// Detach a marker directly, returning its
    /// last byte position when it was present.
    pub fn remove_marker(&mut self, id: AnchorId) -> Option<usize> {
        Arc::make_mut(&mut self.markers).remove_with_pos(id)
    }

    /// Place, move, or detach a marker directly.
    ///
    /// # Errors
    /// `Error::Position` when POS is out of bounds or off a character boundary.
    pub fn set_marker(
        &mut self,
        id: AnchorId,
        at: Option<(usize, Bias)>,
    ) -> Result<(), Error> {
        match at {
            Some((pos, bias)) => {
                self.check_pos(pos)?;
                Arc::make_mut(&mut self.markers).create(id, pos, bias);
            }
            None => {
                Arc::make_mut(&mut self.markers).remove(id);
            }
        }
        Ok(())
    }

    /// Park PLACE under KEY while its buffer is not current and other
    /// buffers edit the text: point, BEGV and ZV become anchors (left, left,
    /// right) that edits move. Only a text with more than one buffer parks.
    pub fn park(&mut self, key: u32, place: &Place) {
        let markers = Arc::make_mut(&mut self.markers);
        for (id, (pos, bias)) in parked_ids(key).into_iter().zip(parked(place)) {
            markers.create(id, pos, bias);
        }
    }

    /// The place parked under KEY, unparked; None when none is.
    pub fn unpark(&mut self, key: u32) -> Option<Place> {
        let markers = Arc::make_mut(&mut self.markers);
        let ids = parked_ids(key);
        let [point, begv, zv] = ids.map(|id| markers.resolve(id));
        for id in ids {
            markers.remove(id);
        }
        Some(Place {
            point: point?,
            begv: begv?,
            zv: zv?,
        })
    }

    /// This version's number: one per applied op.
    #[must_use]
    pub fn version(&self) -> u64 {
        self.version
    }

    /// An insertion of PIECE at PLACE's point, as GNU's `insert` makes it: the
    /// text's own runs PROPS (none: no properties).
    #[must_use]
    pub fn insert_op(
        &self,
        piece: impl Into<Piece>,
        props: Option<Vec<(usize, PropSet<V>)>>,
        place: &Place,
    ) -> Op<V> {
        let (at, piece) = (place.point, piece.into());
        let props = props.unwrap_or_else(|| vec![(piece.len(), PropSet::default())]);
        Op::Insert(Insert {
            at,
            piece,
            props: props.into(),
            before_markers: false,
            moves_point: true,
        })
    }

    /// A text LEN bytes long may be held.
    pub(crate) fn check_len(len: usize) -> Result<(), Error> {
        if len <= max_len() {
            Ok(())
        } else {
            Err(Error::TooLong(len))
        }
    }

    pub(crate) fn check_pos(&self, at: usize) -> Result<(), Error> {
        if at <= self.text.len_bytes() && self.text.is_boundary(at) {
            Ok(())
        } else {
            Err(Error::Position(at))
        }
    }

    /// AT is a boundary inside PLACE's accessible part, ends included
    /// (GNU's insertion signals `args-out-of-range` outside it).
    pub(crate) fn check_visible_pos(&self, at: usize, place: &Place) -> Result<(), Error> {
        self.check_pos(at)?;
        if (place.begv..=place.zv).contains(&at) {
            Ok(())
        } else {
            Err(Error::Position(at))
        }
    }

    /// RANGE lies on boundaries inside PLACE's accessible part (GNU's
    /// `validate_region` for deletions and `put-text-property`).
    pub(crate) fn check_visible_range(
        &self,
        range: &Range<usize>,
        place: &Place,
    ) -> Result<(), Error> {
        self.check_range(range)?;
        if place.begv <= range.start && range.end <= place.zv {
            Ok(())
        } else {
            Err(Error::Range(range.clone()))
        }
    }

    pub(crate) fn check_range(&self, range: &Range<usize>) -> Result<(), Error> {
        let ok = range.start <= range.end
            && range.end <= self.text.len_bytes()
            && self.text.is_boundary(range.start)
            && self.text.is_boundary(range.end);
        if ok {
            Ok(())
        } else {
            Err(Error::Range(range.clone()))
        }
    }

    /// Apply OP through PLACE, the current buffer's (it is shifted, and
    /// bounds the edit): change this version into the next one, and give what
    /// it changed.
    ///
    /// # Errors
    /// An op naming positions or ids the text does not hold, a payload of the
    /// other mode, or an edit outside PLACE's narrowing; nothing changes then.
    pub fn apply(&mut self, op: Op<V>, place: &mut Place) -> Result<Delta<V>, Error> {
        if let Op::SetMultibyte(how) = &op
            && how.multibyte() == self.text.is_multibyte()
        {
            return Ok(Delta::none());
        }
        let delta = self.apply_op(op, place)?;
        self.version += 1;
        Ok(delta)
    }
}

/// A parked place's anchors: point and BEGV stay before an insertion there,
/// ZV goes after it.
fn parked(place: &Place) -> [(usize, Bias); 3] {
    [
        (place.point, Bias::Left),
        (place.begv, Bias::Left),
        (place.zv, Bias::Right),
    ]
}

#[cfg(test)]
mod tests {
    use super::{Buffer, Error, MAX_LEN, Op, TEST_MAX_LEN, TextPiece};
    use crate::props::{self, Key, PropSet, Typed, tests::V};
    use crate::runs::Dir::{Backward, Forward};

    /// The text's own length counts, not only the insertion's.
    #[test]
    fn an_insertion_past_the_limit_is_refused_and_changes_nothing() {
        TEST_MAX_LEN.with(|l| l.set(64));
        let mut buf: Buffer<V> = Buffer::new(&TextPiece::plain(&"a".repeat(60)));
        let mut place = buf.whole();
        buf.goto(&mut place, 30).expect("inside");
        let insert = |buf: &Buffer<V>, place: &_, len: usize| -> Op<V> { buf.insert_op(TextPiece::plain(&"b".repeat(len)), None, place) };
        let (op, before) = (insert(&buf, &place, 5), place);
        assert_eq!(buf.apply(op, &mut place).err(), Some(Error::TooLong(65)));
        assert_eq!((buf.text().internal(0..60), buf.version(), place), (vec![b'a'; 60], 0, before));
        assert_eq!(buf.props().runs().map(|(len, _)| len).sum::<usize>(), 60);
        let op = insert(&buf, &place, 4);
        assert!(buf.apply(op, &mut place).is_ok(), "up to the limit");
        TEST_MAX_LEN.with(|l| l.set(MAX_LEN));
    }

    #[test]
    fn key_mask_skips_unrelated_runs_and_direct_edits_track_changes() {
        let mut buf: Buffer<V> = Buffer::new(&TextPiece::plain(&"a".repeat(20_000)));
        assert!(buf.props_is_empty());
        let face = Key(2);
        let syntax = Key(4);
        let custom = Key(100);
        for i in (0..20_000).step_by(2) {
            assert!(buf.put_props(i..i + 1, &[(face, V::N(u32::try_from(i).unwrap()), Typed::None)]));
        }
        assert!(!buf.props_is_empty());
        assert!(buf.has_prop_key(face));
        assert!(!buf.has_prop_key(syntax));
        assert!(!buf.has_prop_key(custom));
        let unlike = |b: &Buffer<V>, r, k, v: Option<&V>| b.props().prop_unlike_by(Forward, r, k, |p| p.map(|x| &x.value) == v);
        assert_eq!(buf.props().single_prop_change(Forward, 0, 20_000, syntax).0, 20_000);
        assert_eq!(buf.props().single_prop_change(Backward, 20_000, 0, syntax).0, 0);
        assert_eq!(unlike(&buf, 0..20_000, syntax, None), None);

        assert!(buf.put_props(12_345..12_350, &[(syntax, V::N(7), Typed::None)]));
        assert!(buf.put_props(18_000..18_010, &[(custom, V::N(9), Typed::None)]));
        assert!(buf.has_prop_key(syntax));
        assert!(buf.has_prop_key(custom));
        assert_eq!(buf.props().single_prop_change(Forward, 0, 20_000, syntax).0, 12_345);
        assert_eq!(buf.props().single_prop_change(Forward, 12_345, 20_000, syntax).0, 12_350);
        assert_eq!(buf.props().single_prop_change(Backward, 20_000, 0, syntax).0, 12_350);
        assert_eq!(buf.props().single_prop_change(Backward, 12_350, 0, syntax).0, 12_345);
        assert_eq!(unlike(&buf, 0..20_000, custom, None), Some(18_000));
        assert_eq!(unlike(&buf, 12_345..12_350, syntax, Some(&V::N(7))), None);
        assert_eq!(unlike(&buf, 12_345..12_351, syntax, Some(&V::N(7))), Some(12_350));

        assert!(!buf.remove_props(0..20_000, &[Key(999)]));
        assert!(buf.remove_props(0..20_000, &[syntax, custom]));
        assert!(!buf.has_prop_key(syntax));
        assert!(!buf.has_prop_key(custom));
        assert!(buf.set_prop_set(10..20, PropSet::from_pairs(&[(syntax, V::N(1), Typed::None)])));
        assert!(!buf.set_prop_set(10..20, PropSet::from_pairs(&[(syntax, V::N(1), Typed::None)])));
        buf.reset_props();
        assert!(buf.props_is_empty());
    }

    #[test]
    fn monoid_summary_keeps_constant_and_sparse_key_visits_logarithmic() {
        let face = Key(2);
        let fontified = Key(6);
        let t = V::N(1);

        // Hold deciding fontified runs fixed (1 constant run, then 3 runs) while
        // unrelated face runs grow across three orders of magnitude.
        for &n_faces in &[100usize, 1_000, 10_000, 40_000] {
            let len = n_faces * 2;
            let mut buf: Buffer<V> = Buffer::new(&TextPiece::plain(&"a".repeat(len)));
            assert!(buf.put_props(0..len, &[(fontified, t.clone(), Typed::None)]));
            for i in 0..n_faces {
                assert!(buf.put_props(i * 2..i * 2 + 1, &[(face, V::N(u32::try_from(i % 7).unwrap()), Typed::None)]));
            }
            assert!(buf.props().count() >= n_faces);

            // Constant fontified=t across every run: 0 tree node visits.
            assert_eq!(buf.props().single_prop_change(Forward, 0, len, fontified), (len, 0));
            assert_eq!(buf.props().single_prop_change(Backward, len, 0, fontified), (0, 0));
            assert_eq!(
                buf.props().prop_unlike_by_counted(Forward, 0..len, fontified, |p| p.map(|x| &x.value) == Some(&t)),
                (None, 0),
            );

            // Now clear one middle gap (3 deciding fontified runs: t, absent, t).
            let gap = (len / 2)..(len / 2 + 10);
            assert!(buf.remove_props(gap.clone(), &[fontified]));
            let (next_pos, next_visits) = buf.props().single_prop_change(Forward, 0, len, fontified);
            assert_eq!(next_pos, gap.start);
            let (prev_pos, prev_visits) = buf.props().single_prop_change(Backward, len, 0, fontified);
            assert_eq!(prev_pos, gap.end);
            let (unlike_pos, unlike_visits) =
                buf.props().prop_unlike_by_counted(Forward, 0..len, fontified, |p| p.map(|x| &x.value) == Some(&t));
            assert_eq!(unlike_pos, Some(gap.start));

            let budget = 6 * (len.ilog2() as usize + 4);
            assert!(
                next_visits <= budget && prev_visits <= budget && unlike_visits <= budget,
                "n_faces={n_faces}: visits next={next_visits} prev={prev_visits} unlike={unlike_visits} > budget={budget}"
            );
        }
    }

    #[test]
    fn monoid_summary_handles_hashed_key_collisions_and_snapshot_isolation() {
        // Find two keys >= 32 that collide on the same upper hash bit.
        let k1 = Key(100);
        let bit = props::key_bit(k1);
        let k2 = (101u32..10_000)
            .map(Key)
            .find(|&k| props::key_bit(k) == bit)
            .expect("colliding upper key");

        let mut buf: Buffer<V> = Buffer::new(&TextPiece::plain(&"x".repeat(200)));
        assert!(buf.put_props(0..200, &[(k1, V::N(1), Typed::None)]));
        assert!(buf.put_props(50..100, &[(k2, V::N(2), Typed::None)]));
        assert!(buf.put_props(120..140, &[(k1, V::N(3), Typed::None)]));

        let unlike = |r, k, v: Option<&V>| buf.props().prop_unlike_by(Forward, r, k, |p| p.map(|x| &x.value) == v);
        assert_eq!(buf.props().single_prop_change(Forward, 0, 200, k1).0, 120);
        assert_eq!(buf.props().single_prop_change(Forward, 120, 200, k1).0, 140);
        assert_eq!(buf.props().single_prop_change(Backward, 200, 0, k1).0, 140);
        assert_eq!(buf.props().single_prop_change(Backward, 140, 0, k1).0, 120);
        assert_eq!(buf.props().single_prop_change(Forward, 0, 200, k2).0, 50);
        assert_eq!(buf.props().single_prop_change(Forward, 50, 200, k2).0, 100);
        assert_eq!(unlike(0..200, k1, Some(&V::N(1))), Some(120));
        assert_eq!(unlike(0..200, k2, None), Some(50));

        // Verify in-place unique fast paths preserve cloned snapshots untouched.
        let snap = buf.clone();
        assert!(buf.put_props(50..100, &[(k2, V::N(99), Typed::None)]));
        assert!(buf.put_props(45..50, &[(k2, V::N(99), Typed::None)]));
        assert!(buf.put_props(100..105, &[(k2, V::N(99), Typed::None)]));
        assert_eq!(snap.props_at(60).get(k2).map(|p| &p.value), Some(&V::N(2)));
        assert!(snap.props_at(47).get(k2).is_none());
        assert!(snap.props_at(102).get(k2).is_none());
        assert_eq!(buf.props_at(47).get(k2).map(|p| &p.value), Some(&V::N(99)));
        assert_eq!(buf.props_at(102).get(k2).map(|p| &p.value), Some(&V::N(99)));
    }

    #[test]
    fn interior_split_preserves_monoid_summary_and_snapshots() {
        let face = Key(2);
        let fontified = Key(6);
        let len = 4_000usize;
        let mut buf: Buffer<V> = Buffer::new(&TextPiece::plain(&"a".repeat(len)));
        assert!(buf.put_props(0..len, &[(fontified, V::N(1), Typed::None)]));
        let mut snap_at_half = None;
        for i in 0..500 {
            let start = i * 7 + 2;
            let end = start + 3;
            assert!(buf.put_props(start..end, &[(face, V::N(u32::try_from(i % 11).unwrap()), Typed::None)]));
            if i == 250 {
                snap_at_half = Some(buf.clone());
            }
        }
        assert_eq!(buf.props().single_prop_change(Forward, 0, len, fontified), (len, 0));
        assert_eq!(buf.props().single_prop_change(Forward, 0, len, face).0, 2);
        assert_eq!(buf.props().single_prop_change(Forward, 2, len, face).0, 5);
        assert_eq!(buf.props().single_prop_change(Forward, 5, len, face).0, 9);
        assert_eq!(buf.props().single_prop_change(Backward, len, 0, face).0, 499 * 7 + 5);

        let snap = snap_at_half.expect("snapshot taken");
        assert!(snap.props_at(300 * 7 + 3).get(face).is_none());
        assert_eq!(buf.props_at(300 * 7 + 3).get(face).map(|p| &p.value), Some(&V::N(300 % 11)));
        assert_eq!(snap.props().single_prop_change(Forward, 0, len, fontified), (len, 0));
    }

    /// An edit whose plist equals the next run's in another order keeps its
    /// own order and leaves the next run's alone, as GNU's intervals do.
    #[test]
    fn right_edge_keeps_each_plist_order_s3b04() {
        let (p, q) = (Key(10), Key(11));
        let mut buf: Buffer<V> = Buffer::new(&TextPiece::plain("abcd"));
        let left = PropSet::from_pairs(&[(p, V::N(1), Typed::None), (q, V::N(2), Typed::None)]);
        let right = PropSet::from_pairs(&[(q, V::N(2), Typed::None), (p, V::N(3), Typed::None)]);
        assert!(buf.set_prop_set(0..2, left));
        assert!(buf.set_prop_set(2..4, right));
        assert!(buf.put_props(1..2, &[(p, V::N(3), Typed::None)]));
        let keys = |at: usize| -> Vec<Key> { buf.props_at(at).props().iter().map(|e| e.key).collect() };
        assert_eq!((keys(1), keys(2)), (vec![p, q], vec![q, p]));
        assert_eq!(buf.props().count(), 3);
    }
}
