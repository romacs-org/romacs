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
            if other.get(p.key).is_none_or(|q| q.value != p.value) {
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
        a.len() == b.len() && a.iter().zip(b.iter()).all(|(x, y)| x.key == y.key && x.value == y.value)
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

    /// The 64-bit presence mask of keys in this set.
    #[must_use]
    #[inline]
    pub fn mask(&self) -> u64 {
        self.mask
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
    pub fn find_typed<T>(&self, f: impl Fn(&Typed) -> Option<T>) -> Option<T> {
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

    /// The `invisible` value the set holds.
    #[must_use]
    pub fn invisible(&self) -> Option<InvisibleKey> {
        self.find_typed(|t| {
            if let Typed::Invisible(i) = t {
                Some(*i)
            } else {
                None
            }
        })
    }

    /// The `display` value the set holds.
    #[must_use]
    pub fn display(&self) -> Option<DisplayKey> {
        self.find_typed(|t| {
            if let Typed::Display(d) = t {
                Some(*d)
            } else {
                None
            }
        })
    }

    /// Whether the text is read-only or hooked: the core sends a key there
    /// to Lisp (design section 3).
    #[must_use]
    pub fn guarded(&self) -> bool {
        self.props()
            .iter()
            .any(|p| matches!(p.typed, Typed::ReadOnly | Typed::Hooks))
    }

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
    pub fn prop_unlike_by_counted(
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

    /// Put all PAIRS over RANGE in one pass, returning whether any run changed.
    pub fn put_props(&mut self, range: std::ops::Range<usize>, pairs: &[(Key, V, Typed)]) -> bool {
        !pairs.is_empty() && self.map_changed(range, |_, set| set.put_many(pairs))
    }

    /// Remove KEYS over RANGE, returning whether any run changed.
    pub fn remove_props(&mut self, range: std::ops::Range<usize>, keys: &[Key]) -> bool {
        let mask = keys_mask(keys);
        !range.is_empty() && mask != 0 && (self.summary_mask() & mask) != 0 && self.map_changed(range, |_, set| set.without(keys))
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
    /// keys where A and B disagree, minus ALREADY.
    fn reference_diff_mask(a: &PropSet<V>, b: &PropSet<V>, already: u64) -> u64 {
        let mut mask = 0u64;
        for p in a.props() {
            if b.get(p.key).is_none_or(|q| q.value != p.value) {
                mask |= key_bit(p.key);
            }
        }
        for q in b.props() {
            if a.get(q.key).is_none_or(|p| p.value != q.value) {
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
}
