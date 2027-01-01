//! Text property sets: GNU's interval plists, with Lisp values as handles
//! and the display subset the core reads as typed data.

use std::fmt::Debug;
use std::sync::Arc;

/// A Lisp value the store holds for its owner: a counted handle, which
/// the owning VM's collector roots while a copy of it lives. The store
/// compares values with `==` (GNU's `eq`).
///
/// The store clones a value when it makes a property set (a put copies
/// the set's other values with the new one), never for a snapshot or a path
/// copy, which share `Arc`s. Clone and Drop run on whichever thread lets
/// go of a copy, so they never touch the Lisp heap.
pub trait Value: Clone + PartialEq + Debug + Send + Sync + 'static {
    /// Whether the value is nil.
    fn is_nil(&self) -> bool;
}

/// Text-only buffers carry no property values; `()` supplies the unit [`Value`].
impl Value for () {
    fn is_nil(&self) -> bool {
        true
    }
}

/// A symbol, by the owning VM's number for it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Key(pub u32);

/// Bit representing KEY in a 64-bit property-presence mask.
/// Keys 0..32 have exact, collision-free bits; keys >= 32 hash into bits 32..64.
#[must_use]
pub const fn key_bit(key: Key) -> u64 {
    if key.0 < 32 {
        1u64 << key.0
    } else {
        let h = (key.0.wrapping_mul(0x9E37_79B9) >> 27) & 31;
        1u64 << (32 + h)
    }
}

/// Whether KEY's bit in a 64-bit mask is exact (never collides with another key).
#[must_use]
pub const fn key_is_exact_bit(key: Key) -> bool {
    key.0 < 32
}

/// Union mask for a slice of keys.
#[must_use]
pub fn keys_mask(keys: &[Key]) -> u64 {
    keys.iter().fold(0u64, |m, &k| m | key_bit(k))
}

/// The face a property names, interned by the VM's face-spec table.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct FaceKey(pub u32);

/// An `invisible` value, interned by the VM.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct InvisibleKey(pub u32);

/// A `display` value, interned by the VM.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct DisplayKey(pub u32);

/// What the core reads of a property's value, set by the VM when the
/// property is (`Typed::None` for anything else).
#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub enum Typed {
    #[default]
    None,
    Face(FaceKey),
    Invisible(InvisibleKey),
    Display(DisplayKey),
    /// A non-nil `read-only`.
    ReadOnly,
    /// `modification-hooks`, `insert-in-front-hooks`, `insert-behind-hooks`.
    Hooks,
}

/// One property.
#[derive(Clone, Debug)]
pub struct Prop<V> {
    pub key: Key,
    pub value: V,
    pub typed: Typed,
}

/// The properties of a run of text, in GNU's plist order (newest first).
#[derive(Clone, Debug)]
pub struct PropSet<V> {
    props: Option<Arc<[Prop<V>]>>,
    mask: u64,
}

impl<V> Default for PropSet<V> {
    fn default() -> Self {
        Self { props: None, mask: 0 }
    }
}

impl<V: Value> crate::runs::DiffMasked for PropSet<V> {
    #[inline]
    fn diff_mask(&self, other: &Self) -> u64 {
        self.diff_mask_excluding(other, 0)
    }

    #[inline]
    fn diff_mask_excluding(&self, other: &Self, already: u64) -> u64 {
        let uncovered = (self.mask | other.mask) & !already;
        if uncovered == 0 || <Self as crate::runs::Masked>::same_repr(self, other) {
            return 0;
        }
        let shared = self.mask & other.mask & uncovered;
        if shared == 0 {
            return uncovered;
        }
        self.diff_mask_shared(other, uncovered ^ shared, shared)
    }
}

impl<V: Value> PropSet<V> {
    /// Slow path of [`crate::runs::DiffMasked::diff_mask_excluding`] when
    /// `self` and `other` share at least one key bit outside `already`.
    #[inline(never)]
    fn diff_mask_shared(&self, other: &Self, mut diff: u64, mut todo: u64) -> u64 {
        for p in self.props() {
            let bit = key_bit(p.key);
            if (todo & bit) == 0 {
                continue;
            }
            if other.get(p.key).is_none_or(|q| q.value != p.value || q.typed != p.typed) {
                diff |= bit;
                todo &= !bit;
                if todo == 0 {
                    return diff;
                }
            }
        }
        if (todo >> 32) != 0 {
            for q in other.props() {
                if !key_is_exact_bit(q.key) {
                    let bit = key_bit(q.key);
                    if (todo & bit) != 0 && self.get(q.key).is_none() {
                        diff |= bit;
                        todo &= !bit;
                        if (todo >> 32) == 0 {
                            break;
                        }
                    }
                }
            }
        }
        diff
    }
}

impl<V: Value> crate::runs::Masked for PropSet<V> {
    #[inline]
    fn mask(&self) -> u64 {
        self.mask
    }

    #[inline]
    fn same_repr(&self, other: &Self) -> bool {
        match (&self.props, &other.props) {
            (None, None) => true,
            (Some(a), Some(b)) => Arc::ptr_eq(a, b),
            _ => false,
        }
    }

    #[inline]
    fn same_order(&self, other: &Self) -> bool {
        if self.same_repr(other) {
            return true;
        }
        let (a, b) = (self.props.as_deref().unwrap_or(&[]), other.props.as_deref().unwrap_or(&[]));
        a.len() == b.len()
            && a.iter()
                .zip(b.iter())
                .all(|(x, y)| x.key == y.key && x.value == y.value && x.typed == y.typed)
    }
}

impl<V: Value> PartialEq for PropSet<V> {
    /// GNU's `intervals_equal`: the same keys with `eq` values, any order.
    fn eq(&self, other: &Self) -> bool {
        if self.mask != other.mask {
            return false;
        }
        if let (Some(a), Some(b)) = (&self.props, &other.props)
            && Arc::ptr_eq(a, b)
        {
            return true;
        }
        let (a, b) = (self.props(), other.props());
        a.len() == b.len()
            && a.iter()
                .all(|p| other.get(p.key).is_some_and(|q| q.value == p.value))
    }
}

impl<V: Value> PropSet<V> {
    fn of(props: Vec<Prop<V>>) -> Self {
        if props.is_empty() {
            Self::default()
        } else {
            let mask = props.iter().fold(0u64, |m, p| m | key_bit(p.key));
            Self { props: Some(Arc::from(props)), mask }
        }
    }

    /// Build a set from PAIRS in plist order (first occurrence of each key wins
    /// and stays first, matching GNU's `set-text-properties`).
    #[must_use]
    pub fn from_pairs(pairs: &[(Key, V, Typed)]) -> Self {
        if pairs.is_empty() {
            return Self::default();
        }
        let mut props: Vec<Prop<V>> = Vec::with_capacity(pairs.len());
        let mut mask = 0u64;
        for (key, value, typed) in pairs {
            let bit = key_bit(*key);
            if (mask & bit) != 0 && props.iter().any(|p| p.key == *key) {
                continue;
            }
            mask |= bit;
            props.push(Prop { key: *key, value: value.clone(), typed: typed.clone() });
        }
        Self { props: Some(Arc::from(props)), mask }
    }

    /// A set of PROPS, in plist order, whose keys are distinct: one
    /// allocation, nothing compared.
    #[must_use]
    pub fn from_distinct(props: impl IntoIterator<Item = Prop<V>>) -> Self {
        let props: Arc<[Prop<V>]> = props.into_iter().collect();
        debug_assert!(props.iter().enumerate().all(|(i, p)| props[..i].iter().all(|q| q.key != p.key)), "keys repeat");
        if props.is_empty() {
            return Self::default();
        }
        let mask = props.iter().fold(0u64, |m, p| m | key_bit(p.key));
        Self { props: Some(props), mask }
    }

    /// The properties, newest first.
    #[must_use]
    #[inline]
    pub fn props(&self) -> &[Prop<V>] {
        self.props.as_deref().unwrap_or(&[])
    }

    /// Whether there are none.
    #[must_use]
    #[inline]
    pub fn is_empty(&self) -> bool {
        self.props.is_none()
    }

    /// Opaque address of the shared slice (`None` when empty) for deduplicating
    /// GC/handle accounting across runs that share one `PropSet` `Arc`.
    #[must_use]
    #[inline]
    pub fn arc_ptr(&self) -> Option<usize> {
        self.props.as_ref().map(|a| Arc::as_ptr(a).addr())
    }

    /// The shared slice's address: runs that share a set share it.
    #[cfg(test)]
    pub(crate) fn shared(&self) -> Option<*const [Prop<V>]> {
        self.props.as_ref().map(Arc::as_ptr)
    }

    /// KEY's property.
    #[must_use]
    #[inline]
    pub fn get(&self, key: Key) -> Option<&Prop<V>> {
        if (self.mask & key_bit(key)) == 0 {
            return None;
        }
        self.props().iter().find(|p| p.key == key)
    }

    /// The set with KEY bound to VALUE: in place when present, else first.
    #[must_use]
    pub fn put(&self, key: Key, value: &V, typed: &Typed) -> Self {
        if let Some(p) = self.get(key)
            && p.value == *value
            && p.typed == *typed
        {
            return self.clone();
        }
        let prop = Prop { key, value: value.clone(), typed: typed.clone() };
        let mask = self.mask | key_bit(key);
        let old = self.props();
        if old.is_empty() {
            return Self { props: Some(Arc::new([prop])), mask };
        }
        if old.len() == 1 {
            let arc: Arc<[Prop<V>]> = if old[0].key == key {
                Arc::new([prop])
            } else {
                Arc::new([prop, old[0].clone()])
            };
            return Self { props: Some(arc), mask };
        }
        let arc: Arc<[Prop<V>]> = if let Some(idx) = old.iter().position(|p| p.key == key) {
            (0..old.len()).map(|i| if i == idx { prop.clone() } else { old[i].clone() }).collect()
        } else {
            (0..=old.len()).map(|i| if i == 0 { prop.clone() } else { old[i - 1].clone() }).collect()
        };
        Self { props: Some(arc), mask }
    }

    /// The set with every `(key, value, typed)` in PAIRS applied in order.
    /// Single cardinality dispatch: 0 -> clone, 1 -> direct small-Arc `put`, many -> one `Vec`.
    #[must_use]
    pub fn put_many(&self, pairs: &[(Key, V, Typed)]) -> Self {
        match pairs {
            [] => self.clone(),
            [(key, value, typed)] => self.put(*key, value, typed),
            _ => {
                if pairs.iter().all(|(k, v, t)| self.get(*k).is_some_and(|p| p.value == *v && p.typed == *t)) {
                    return self.clone();
                }
                let mut props = self.props().to_vec();
                for (key, value, typed) in pairs {
                    if let Some(p) = props.iter_mut().find(|p| p.key == *key) {
                        p.value = value.clone();
                        p.typed = typed.clone();
                    } else {
                        props.insert(0, Prop { key: *key, value: value.clone(), typed: typed.clone() });
                    }
                }
                Self::of(props)
            }
        }
    }

    /// The set without KEYS.
    #[must_use]
    pub fn without(&self, keys: &[Key]) -> Self {
        if self.is_empty() || (self.mask & keys_mask(keys)) == 0 {
            return self.clone();
        }
        let kept: Vec<Prop<V>> = self
            .props()
            .iter()
            .filter(|p| !keys.contains(&p.key))
            .cloned()
            .collect();
        if kept.len() == self.props().len() {
            return self.clone();
        }
        Self::of(kept)
    }

    /// The first property whose typed value F picks.
    pub(crate) fn find_typed<T>(&self, f: impl Fn(&Typed) -> Option<T>) -> Option<T> {
        self.props().iter().find_map(|p| f(&p.typed))
    }

    /// The face the set names.
    #[must_use]
    pub fn face(&self) -> Option<FaceKey> {
        self.find_typed(|t| {
            if let Typed::Face(f) = t {
                Some(*f)
            } else {
                None
            }
        })
    }
}

/// Union mask for a slice of `(key, value, typed)` pairs.
fn pairs_mask<V>(pairs: &[(Key, V, Typed)]) -> u64 {
    pairs.iter().fold(0u64, |m, (k, _, _)| m | key_bit(*k))
}

/// True when `summary` and its root `sample` prove every run in the subtree
/// already carries every `(key, value, typed)` pair in `pairs`.
fn can_skip_put<V: Value>(
    summary: &crate::runs::RunSummary,
    sample: &PropSet<V>,
    pairs: &[(Key, V, Typed)],
    mask: u64,
) -> bool {
    (summary.changed_mask & mask) == 0
        && (summary.mask & mask) == mask
        && pairs
            .iter()
            .all(|(k, v, t)| sample.get(*k).is_some_and(|p| p.value == *v && p.typed == *t))
}

/// True when `summary` and its root `sample` prove no run in the subtree
/// carries any key in `keys`.
fn can_skip_remove<V: Value>(
    summary: &crate::runs::RunSummary,
    sample: &PropSet<V>,
    keys: &[Key],
    mask: u64,
) -> bool {
    (summary.mask & mask) == 0
        || ((summary.changed_mask & mask) == 0 && keys.iter().all(|&k| sample.get(k).is_none()))
}

/// Classify a subtree summary when searching for bytes where KEY fails PRED.
fn classify_key_unlike<V: Value>(
    (s, sample): (&crate::runs::RunSummary, &PropSet<V>),
    key: Key,
    bit: u64,
    absent_ok: bool,
    pred: &impl Fn(Option<&Prop<V>>) -> bool,
) -> crate::tree::SubtreeDecision {
    use crate::tree::SubtreeDecision::{AllMatch, Descend, Skip};
    if (s.mask & bit) == 0 {
        if absent_ok { Skip } else { AllMatch }
    } else if (s.changed_mask & bit) == 0 {
        if pred(sample.get(key)) { Skip } else { AllMatch }
    } else {
        Descend
    }
}

impl<V: Value> crate::runs::Runs<PropSet<V>> {
    #[must_use] #[inline] pub fn props_is_empty(&self) -> bool { self.summary_mask() == 0 }

    /// Whether any byte carries KEY. O(1) for `key.0 < 32` or absent; O(log r) otherwise.
    #[must_use] #[inline]
    pub fn has_prop_key(&self, key: Key) -> bool {
        let bit = key_bit(key);
        (self.summary_mask() & bit) != 0
            && (key_is_exact_bit(key) || self.find_first_in(0..self.len(), bit, |s| s.get(key).is_some()).is_some())
    }

    /// Directional monoid search: first (`Forward`) or end-of-last (`Backward`) byte
    /// in RANGE where KEY does not satisfy PRED, returning `(hit, node_visits)`.
    #[must_use]
    pub(crate) fn prop_unlike_by_counted(
        &self,
        dir: crate::runs::Dir,
        range: std::ops::Range<usize>,
        key: Key,
        pred: impl Fn(Option<&Prop<V>>) -> bool,
    ) -> (Option<usize>, usize) {
        let end = range.end.min(self.len());
        if range.start >= end { return (None, 0); }
        let (bit, absent_ok) = (key_bit(key), pred(None));
        if let Some(root) = self.root_sample() {
            match classify_key_unlike(root, key, bit, absent_ok, &pred) {
                crate::tree::SubtreeDecision::Skip => return (None, 0),
                crate::tree::SubtreeDecision::AllMatch => {
                    return (Some(if dir == crate::runs::Dir::Forward { range.start } else { end }), 0);
                }
                crate::tree::SubtreeDecision::Descend => {}
            }
        }
        let mut search = range.start..end;
        if dir == crate::runs::Dir::Forward
            && let Some((set, run)) = self.at(search.start)
        {
            if !pred(set.get(key)) { return (Some(search.start), 1); }
            if run.end >= search.end { return (None, 1); }
            search.start = run.end;
        }
        self.find_byte_counted(dir, search, |s| classify_key_unlike(s, key, bit, absent_ok, &pred), |set| !pred(set.get(key)))
    }

    #[must_use]
    pub fn prop_unlike_by(&self, dir: crate::runs::Dir, range: std::ops::Range<usize>, key: Key, pred: impl Fn(Option<&Prop<V>>) -> bool) -> Option<usize> {
        self.prop_unlike_by_counted(dir, range, key, pred).0
    }

    /// Directional single-key change query (`Forward` or `Backward`), comparing values with SAME.
    #[must_use]
    pub fn single_prop_change_by_counted(
        &self,
        dir: crate::runs::Dir,
        at: usize,
        limit: usize,
        key: Key,
        same: impl Fn(Option<&Prop<V>>, Option<&Prop<V>>) -> bool,
    ) -> (usize, usize) {
        let bit = key_bit(key);
        let empty = if dir == crate::runs::Dir::Forward { at >= limit } else { at <= limit };
        if empty || (self.summary_mask() & bit) == 0 || (self.summary_changed_mask() & bit) == 0 {
            return (limit, 0);
        }
        match dir {
            crate::runs::Dir::Forward => {
                let Some(((s0, r0), next)) = self.at_with_next(at) else { return (limit, 0) };
                if r0.end >= limit { return (limit, 0); }
                let want = s0.get(key);
                let Some((s1, r1)) = next else { return (limit, 0) };
                if !same(want, s1.get(key)) { return (r1.start, 0); }
                if r1.end >= limit { return (limit, 0); }
                let (hit, visits) = self.prop_unlike_by_counted(dir, r1.end..limit, key, |p| same(want, p));
                (hit.unwrap_or(limit), visits)
            }
            crate::runs::Dir::Backward => {
                let Some((s0, r0)) = self.at(at - 1) else { return (limit, 0) };
                if r0.start <= limit { return (limit, 0); }
                let want = s0.get(key);
                let (hit, visits) = self.prop_unlike_by_counted(dir, limit..r0.start, key, |p| same(want, p));
                (hit.unwrap_or(limit), visits)
            }
        }
    }

    /// Single-key change query comparing raw `Option<&V>` equality, returning `(byte, visits)`.
    #[must_use]
    pub fn single_prop_change(&self, dir: crate::runs::Dir, at: usize, limit: usize, key: Key) -> (usize, usize) {
        self.single_prop_change_by_counted(dir, at, limit, key, |a, b| a.map(|x| &x.value) == b.map(|x| &x.value))
    }

    /// Put all PAIRS over RANGE in one pass, returning `(changed, node_visits)`.
    pub(crate) fn put_props_counted(
        &mut self,
        range: std::ops::Range<usize>,
        pairs: &[(Key, V, Typed)],
    ) -> (bool, usize) {
        if pairs.is_empty() {
            return (false, 0);
        }
        let mask = pairs_mask(pairs);
        self.map_changed_pruned_counted(
            range,
            |summary, sample| can_skip_put(summary, sample, pairs, mask),
            |_, set| set.put_many(pairs),
        )
    }

    /// Put all PAIRS over RANGE in one pass, returning whether any run changed.
    #[inline]
    pub fn put_props(&mut self, range: std::ops::Range<usize>, pairs: &[(Key, V, Typed)]) -> bool {
        self.put_props_counted(range, pairs).0
    }

    /// Remove KEYS over RANGE, returning `(changed, node_visits)`.
    pub(crate) fn remove_props_counted(
        &mut self,
        range: std::ops::Range<usize>,
        keys: &[Key],
    ) -> (bool, usize) {
        let mask = keys_mask(keys);
        if range.is_empty() || mask == 0 || (self.summary_mask() & mask) == 0 {
            return (false, 0);
        }
        self.map_changed_pruned_counted(
            range,
            |summary, sample| can_skip_remove(summary, sample, keys, mask),
            |_, set| set.without(keys),
        )
    }

    /// Remove KEYS over RANGE, returning whether any run changed.
    #[inline]
    pub fn remove_props(&mut self, range: std::ops::Range<usize>, keys: &[Key]) -> bool {
        self.remove_props_counted(range, keys).0
    }

    /// Replace RANGE with a uniform property SET, returning whether anything changed.
    pub fn set_prop_set(&mut self, range: std::ops::Range<usize>, set: PropSet<V>) -> bool {
        if range.is_empty() || self.at(range.start).is_some_and(|(cur, r)| r.end >= range.end && *cur == set) {
            return false;
        }
        let len = range.len();
        self.splice(range, Self::new(len, set));
        true
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A test value: nil or a symbol-like number.
    #[derive(Clone, Debug, PartialEq)]
    pub(crate) enum V {
        Nil,
        N(u32),
    }

    impl Value for V {
        fn is_nil(&self) -> bool {
            *self == V::Nil
        }
    }

    const FACE: Key = Key(1);
    const MOUSE: Key = Key(2);

    fn set(props: &[(Key, V, Typed)]) -> PropSet<V> {
        props
            .iter()
            .rev()
            .fold(PropSet::default(), |s, (k, v, t)| s.put(*k, v, t))
    }

    #[test]
    fn equality_ignores_order_and_compares_values() {
        let a = set(&[(FACE, V::N(1), Typed::None), (MOUSE, V::N(2), Typed::None)]);
        let b = set(&[(MOUSE, V::N(2), Typed::None), (FACE, V::N(1), Typed::None)]);
        assert_eq!(a, b);
        assert_ne!(a, a.put(FACE, &V::N(3), &Typed::None));
        assert_eq!(a.put(FACE, &V::N(3), &Typed::None).props()[0].key, FACE);
    }

    /// Two distinct hashed keys (`>= 32`) sharing the exact same mask bit.
    fn colliding_hashed_keys() -> (Key, Key) {
        let first = Key(32);
        let bit = key_bit(first);
        let second = (33..1024).map(Key).find(|&k| key_bit(k) == bit).expect("pigeonhole collision");
        (first, second)
    }

    /// Reference oracle for `diff_mask_excluding`: union of `key_bit` over all
    /// keys where A and B disagree in value or typed payload, minus ALREADY.
    fn reference_diff_mask(a: &PropSet<V>, b: &PropSet<V>, already: u64) -> u64 {
        let mut mask = 0u64;
        for p in a.props() {
            if b.get(p.key).is_none_or(|q| q.value != p.value || q.typed != p.typed) {
                mask |= key_bit(p.key);
            }
        }
        for q in b.props() {
            if a.get(q.key).is_none_or(|p| p.value != q.value || p.typed != q.typed) {
                mask |= key_bit(q.key);
            }
        }
        mask & !already
    }

    #[test]
    fn diff_mask_excluding_matches_reference_across_exact_and_colliding_keys() {
        use crate::runs::DiffMasked;
        let (h1, h2) = colliding_hashed_keys();
        let h3 = Key(33);
        let sets = [
            PropSet::default(),
            set(&[(FACE, V::N(1), Typed::None)]),
            set(&[(FACE, V::N(2), Typed::None)]),
            set(&[(MOUSE, V::N(1), Typed::None)]),
            set(&[(FACE, V::N(1), Typed::None), (MOUSE, V::N(2), Typed::None)]),
            set(&[(MOUSE, V::N(2), Typed::None), (FACE, V::N(1), Typed::None)]),
            set(&[(h1, V::N(1), Typed::None)]),
            set(&[(h2, V::N(1), Typed::None)]),
            set(&[(h1, V::N(1), Typed::None), (h2, V::N(2), Typed::None)]),
            set(&[(h1, V::N(1), Typed::None), (h2, V::N(3), Typed::None)]),
            set(&[(h1, V::N(9), Typed::None), (h2, V::N(2), Typed::None)]),
            set(&[(FACE, V::N(1), Typed::None), (h1, V::N(1), Typed::None), (h3, V::N(5), Typed::None)]),
            set(&[(FACE, V::N(2), Typed::None), (h1, V::N(1), Typed::None), (h2, V::N(4), Typed::None)]),
        ];
        let masks = [
            0u64,
            key_bit(FACE),
            key_bit(h1),
            key_bit(FACE) | key_bit(MOUSE),
            key_bit(FACE) | key_bit(h1) | key_bit(h3),
            u64::MAX,
        ];
        for a in &sets {
            assert_eq!(a.diff_mask_excluding(&a.clone(), 0), 0);
            for b in &sets {
                for &already in &masks {
                    assert_eq!(
                        a.diff_mask_excluding(b, already),
                        reference_diff_mask(a, b, already),
                        "a={a:?} b={b:?} already={already:#x}"
                    );
                }
            }
        }
    }

    #[test]
    fn diff_mask_and_same_order_track_typed_differences() {
        use crate::runs::{DiffMasked, Masked};
        let (h1, h2) = colliding_hashed_keys();
        let a = set(&[(FACE, V::N(1), Typed::None), (h1, V::N(2), Typed::None)]);
        let b = set(&[(FACE, V::N(1), Typed::Face(FaceKey(7))), (h1, V::N(2), Typed::None)]);
        let c = set(&[(FACE, V::N(1), Typed::None), (h1, V::N(2), Typed::ReadOnly)]);
        let d = set(&[(FACE, V::N(1), Typed::None), (h1, V::N(2), Typed::None), (h2, V::N(3), Typed::None)]);

        // PartialEq follows GNU intervals_equal (ignores Typed), while same_order & diff_mask track Typed.
        assert_eq!(a, b);
        assert_eq!(a, c);
        assert!(!a.same_order(&b));
        assert!(!a.same_order(&c));
        assert_eq!(a.diff_mask(&b), key_bit(FACE));
        assert_eq!(b.diff_mask(&a), key_bit(FACE));
        assert_eq!(a.diff_mask(&c), key_bit(h1));
        assert_eq!(c.diff_mask(&a), key_bit(h1));
        assert_eq!(c.diff_mask(&d), key_bit(h1));
        assert_eq!(d.diff_mask(&c), key_bit(h1));
    }

    type ExactProps = Vec<(Key, V, Typed)>;

    fn exact_props(set: &PropSet<V>) -> ExactProps {
        set.props().iter().map(|p| (p.key, p.value.clone(), p.typed.clone())).collect()
    }

    fn exact_runs(runs: &crate::runs::Runs<PropSet<V>>) -> Vec<(usize, ExactProps)> {
        runs.runs().map(|(len, s)| (len, exact_props(s))).collect()
    }

    pub(crate) fn assert_canonical_and_summaries(runs: &crate::runs::Runs<PropSet<V>>) {
        use crate::runs::{DiffMasked, Masked};
        let flat: Vec<(usize, &PropSet<V>)> = runs.runs().collect();
        for pair in flat.windows(2) {
            assert!(!pair[0].1.same_order(pair[1].1), "adjacent runs not coalesced: {pair:?}");
        }
        if let Some(root) = runs.root_branch() {
            let mut offset = 0usize;
            let rows: Vec<_> = flat.iter().map(|&(len, s)| {
                let r = offset..offset + len;
                offset += len;
                (r, s)
            }).collect();
            verify_branch_summary(&root, &rows);
        }
        // Quick sanity on root DiffMasked consistency.
        if let Some((first, rest)) = flat.split_first() {
            let mut expected_mask = first.1.mask();
            let mut expected_changed = 0u64;
            for &(_, s) in rest {
                expected_mask |= s.mask();
                expected_changed |= first.1.diff_mask(s);
            }
            assert_eq!(runs.summary_mask(), expected_mask);
            assert_eq!(runs.summary_changed_mask(), expected_changed);
        }
    }

    fn verify_branch_summary(
        node: &crate::tree::Branch<'_, crate::runs::Run<PropSet<V>>>,
        rows: &[(std::ops::Range<usize>, &PropSet<V>)],
    ) {
        use crate::runs::{DiffMasked, Masked};
        let root_idx = rows
            .iter()
            .position(|(_, s)| std::ptr::eq(*s, &raw const node.item().value))
            .expect("node item present in rows");
        let total_len: usize = rows.iter().map(|(r, _)| r.len()).sum();
        assert_eq!(node.summary().len, total_len);
        assert_eq!(node.count(), rows.len());
        let mut mask = 0u64;
        let mut changed = 0u64;
        for &(_, s) in rows {
            mask |= s.mask();
            changed |= node.item().value.diff_mask(s);
        }
        assert_eq!(node.summary().mask, mask);
        assert_eq!(node.summary().changed_mask, changed);
        let mut children = node.children();
        for side in [&rows[..root_idx], &rows[root_idx + 1..]] {
            if !side.is_empty() {
                verify_branch_summary(&children.next().expect("child"), side);
            }
        }
        assert!(children.next().is_none());
    }

    fn naive_map_runs(
        model: &mut Vec<(usize, PropSet<V>)>,
        range: &std::ops::Range<usize>,
        mut f: impl FnMut(&PropSet<V>) -> PropSet<V>,
    ) -> bool {
        use crate::runs::Masked;
        let total: usize = model.iter().map(|(l, _)| *l).sum();
        let end = range.end.min(total);
        if range.start >= end {
            return false;
        }
        let mut out: Vec<(usize, PropSet<V>)> = Vec::with_capacity(model.len() + 2);
        let mut push = |len: usize, val: PropSet<V>| {
            if len == 0 {
                return;
            }
            if let Some(last) = out.last_mut()
                && last.1.same_order(&val)
            {
                last.0 += len;
            } else {
                out.push((len, val));
            }
        };
        let mut pos = 0usize;
        let mut changed = false;
        for (len, val) in model.drain(..) {
            let run_end = pos + len;
            if run_end <= range.start || pos >= end {
                push(len, val);
            } else {
                if pos < range.start {
                    push(range.start - pos, val.clone());
                }
                let mid_len = run_end.min(end) - pos.max(range.start);
                let now = f(&val);
                if now != val {
                    changed = true;
                }
                push(mid_len, now);
                if run_end > end {
                    push(run_end - end, val);
                }
            }
            pos = run_end;
        }
        *model = out;
        changed
    }

    #[test]
    fn map_pruned_matches_naive_oracle_across_random_edits() {
        let (h1, h2) = colliding_hashed_keys();
        let keys = [FACE, MOUSE, Key(5), h1, h2, Key(33)];
        let typed_choices = [Typed::None, Typed::Face(FaceKey(1)), Typed::Face(FaceKey(2)), Typed::ReadOnly];
        let mut seed = 0x5EED_CAFE_1234_5678_u64;
        let mut next = |n: usize| {
            seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
            usize::try_from(seed >> 32).expect("32 bits") % n
        };
        let mut runs = crate::runs::Runs::new(96, PropSet::default());
        let mut model: Vec<(usize, PropSet<V>)> = vec![(96, PropSet::default())];

        for step in 0..450 {
            let len = runs.len();
            let range = match next(6) {
                0 => {
                    let a = next(len + 3);
                    a..a
                }
                1 => {
                    let a = next(len + 5);
                    let b = a + next(12);
                    a..b
                }
                2 => 0..len,
                _ => {
                    let a = next(len);
                    let b = a + 1 + next(len - a);
                    a..b
                }
            };
            let snap = runs.clone();
            let snap_exact = exact_runs(&snap);
            let root_before = runs.root_branch().map(|b| b.address());
            let (got_changed, want_changed) = if next(5) < 3 {
                let n_pairs = next(4);
                let mut pairs = Vec::with_capacity(n_pairs + 1);
                for _ in 0..n_pairs {
                    let k = keys[next(keys.len())];
                    let v = if next(4) == 0 { V::Nil } else { V::N(u32::try_from(next(4)).expect("small")) };
                    let t = typed_choices[next(typed_choices.len())].clone();
                    pairs.push((k, v, t));
                }
                // Occasionally inject duplicate keys (same or differing value/typed).
                if !pairs.is_empty() && next(4) == 0 {
                    let dup_k = pairs[0].0;
                    let dup_v = if next(2) == 0 { pairs[0].1.clone() } else { V::N(99) };
                    let dup_t = typed_choices[next(typed_choices.len())].clone();
                    pairs.push((dup_k, dup_v, dup_t));
                }
                let got = runs.put_props(range.clone(), &pairs);
                let want = !pairs.is_empty()
                    && naive_map_runs(&mut model, &range, |s| s.put_many(&pairs));
                (got, want)
            } else {
                let n_keys = next(4);
                let rem: Vec<Key> = (0..n_keys).map(|_| keys[next(keys.len())]).collect();
                let got = runs.remove_props(range.clone(), &rem);
                let want = !rem.is_empty()
                    && naive_map_runs(&mut model, &range, |s| s.without(&rem));
                (got, want)
            };

            assert_eq!(got_changed, want_changed, "step={step} range={range:?}");
            let expected_exact: Vec<_> = model.iter().map(|(l, s)| (*l, exact_props(s))).collect();
            assert_eq!(exact_runs(&runs), expected_exact, "step={step} range={range:?}");
            assert_eq!(exact_runs(&snap), snap_exact, "COW snapshot mutated at step={step}");
            if expected_exact == snap_exact {
                assert_eq!(
                    runs.root_branch().map(|b| b.address()),
                    root_before,
                    "no-op allocated a new root at step={step} range={range:?}"
                );
            }
            assert_canonical_and_summaries(&runs);
            if step % 25 == 0 {
                assert_canonical_and_summaries(&snap);
            }
        }
    }

    #[test]
    fn sparse_put_and_remove_prune_untouched_subtrees_in_log_visits() {
        let fontified = Key(3);
        let rare = Key(4);
        let absent = Key(5);
        let (h1, h2) = colliding_hashed_keys();
        let n_runs = 20_000usize;
        let sets: Vec<PropSet<V>> = (0..7_u32)
            .map(|i| {
                PropSet::from_pairs(&[
                    (FACE, V::N(i), Typed::None),
                    (fontified, V::N(1), Typed::None),
                    (h1, V::N(42), Typed::None),
                ])
            })
            .collect();
        let mut runs = crate::runs::Runs::from_coalesced((0..n_runs).map(|i| (2, sets[i % sets.len()].clone())));
        let len = runs.len();
        assert_eq!(runs.count(), n_runs);
        let snap = runs.clone();
        let root_addr = runs.root_branch().expect("nonempty").address();

        // 1. Absent exact key: 0 visits, root untouched.
        assert_eq!(runs.remove_props_counted(0..len, &[absent]), (false, 0));
        assert_eq!(runs.root_branch().expect("nonempty").address(), root_addr);

        // 2. Absent colliding hashed key (h2 collides with present constant h1): <= 1 visit, root untouched.
        let (ch, visits) = runs.remove_props_counted(0..len, &[h2]);
        assert!(!ch && visits <= 1, "colliding absent key: ch={ch} visits={visits}");
        assert_eq!(runs.root_branch().expect("nonempty").address(), root_addr);

        // 3. Key present at 0..2 only, removed over subrange 100..len: prunes untouched subtrees, zero root mutation.
        assert!(runs.put_props(0..2, &[(rare, V::N(9), Typed::None)]));
        let sub_snap = runs.clone();
        let sub_root = runs.root_branch().expect("nonempty").address();
        let (ch, visits) = runs.remove_props_counted(100..len, &[rare]);
        assert!(!ch && visits < 120, "subrange absent key: ch={ch} visits={visits}");
        assert_eq!(runs.root_branch().expect("nonempty").address(), sub_root);
        assert_eq!(exact_runs(&sub_snap), exact_runs(&runs));

        // 4. Key present on 5 scattered runs: O(5 log R) visits, canonical result, snapshot preserved.
        for idx in [100, 4_000, 10_000, 15_000, 19_500] {
            assert!(runs.put_props(idx * 2..idx * 2 + 2, &[(rare, V::N(9), Typed::None)]));
        }
        let before_remove_snap = runs.clone();
        let (ch, visits) = runs.remove_props_counted(0..len, &[rare]);
        assert!(ch && visits < 400, "sparse 5-run remove: ch={ch} visits={visits}");
        assert!(!runs.has_prop_key(rare));
        assert!(before_remove_snap.has_prop_key(rare));
        assert_eq!(runs.count(), n_runs);

        // 5. put_props where target property is already set on all 20,000 runs: <= 1 visit, root untouched.
        let clean_root = runs.root_branch().expect("nonempty").address();
        let (ch, visits) = runs.put_props_counted(0..len, &[(fontified, V::N(1), Typed::None)]);
        assert!(!ch && visits <= 1, "all-set put: ch={ch} visits={visits}");
        assert_eq!(runs.root_branch().expect("nonempty").address(), clean_root);

        // 6. put_props where 5 scattered runs differ: O(5 log R) visits.
        for (i, idx) in [200, 5_000, 11_000, 16_000, 19_800].into_iter().enumerate() {
            if i < 3 {
                assert!(runs.remove_props(idx * 2..idx * 2 + 2, &[fontified]));
            } else {
                assert!(runs.put_props(idx * 2..idx * 2 + 2, &[(fontified, V::N(2), Typed::None)]));
            }
        }
        let (ch, visits) = runs.put_props_counted(0..len, &[(fontified, V::N(1), Typed::None)]);
        assert!(ch && visits < 400, "sparse 5-run put: ch={ch} visits={visits}");
        assert_eq!(runs.single_prop_change(crate::runs::Dir::Forward, 0, len, fontified), (len, 0));

        // 7. Typed-only difference on 5 runs: must NOT be skipped, must still prune other 19,995 runs!
        for idx in [300, 6_000, 12_000, 17_000, 19_900] {
            let _ = runs.put_props(idx * 2..idx * 2 + 2, &[(fontified, V::N(1), Typed::ReadOnly)]);
        }
        let (ch, visits) = runs.put_props_counted(0..len, &[(fontified, V::N(1), Typed::None)]);
        assert!(!ch && visits < 400, "sparse 5-run typed-only put: ch={ch} visits={visits}");
        for idx in [300, 6_000, 12_000, 17_000, 19_900] {
            let p = runs.at(idx * 2).expect("run").0.get(fontified).expect("fontified");
            assert_eq!(p.typed, Typed::None, "typed not updated at run {idx}");
        }
        assert_eq!(runs.summary_changed_mask() & key_bit(fontified), 0);
        assert_eq!(snap.count(), n_runs);
    }

    #[test]
    fn massive_coalescing_keeps_tree_canonical_and_shallow() {
        let rare = Key(4);
        let sets: Vec<PropSet<V>> = (0..7_u32)
            .map(|i| PropSet::from_pairs(&[(FACE, V::N(i), Typed::None)]))
            .collect();
        let mut runs = crate::runs::Runs::from_coalesced((0..20_000_usize).map(|i| (2, sets[i % sets.len()].clone())));
        let len = runs.len();
        let snap = runs.clone();
        assert!(runs.put_props(0..len, &[(FACE, V::N(0), Typed::None)]));
        assert_eq!((runs.count(), runs.depth(), runs.len()), (1, 1, len));
        assert_eq!(snap.count(), 20_000);

        let mut partial = crate::runs::Runs::from_coalesced((0..10_000_usize).map(|i| {
            let set = if i % 3 == 0 {
                PropSet::from_pairs(&[(FACE, V::N(0), Typed::None), (rare, V::N(1), Typed::None)])
            } else {
                PropSet::from_pairs(&[(FACE, V::N(u32::try_from(i % 2).expect("bit")), Typed::None)])
            };
            (2, set)
        }));
        assert!(partial.remove_props(0..partial.len(), &[rare]));
        assert!(partial.count() < 10_000);
        assert!(
            partial.depth() <= 6 * partial.count().ilog2() as usize,
            "depth {} for {} runs",
            partial.depth(),
            partial.count()
        );
        assert_canonical_and_summaries(&partial);
    }
}
