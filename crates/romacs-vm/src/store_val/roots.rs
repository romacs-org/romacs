//! Property handles outside the VM are roots. Count the handles the
//! VM owns first, including its unreachable buffers and frozen regions,
//! so a cycle wholly inside the VM can still die. A frozen string's value
//! names its own region, which is always such a cycle.
use super::{StorePool, StoreVal};
use crate::{HashSet, Value, Vm, data};
use romacs_store::{PropSet, Runs};

#[derive(Default)]
struct Owners {
    seen: HashSet<usize>,
    counts: Vec<u32>,
}

impl Owners {
    /// A shared property set owns its handles just once, however many
    /// runs or buffers use it.
    fn count(&mut self, runs: &Runs<PropSet<StoreVal>>, slots: usize,
             stop: &mut impl FnMut() -> bool) -> Option<()> {
        if runs.props_is_empty() { return Some(()); }
        if self.counts.is_empty() { self.counts.resize(slots, 0); }
        for (_, set) in runs.iter(0..runs.len()) {
            if stop() { return None; }
            if let Some(ptr) = set.arc_ptr() && self.seen.insert(ptr) {
                for p in set.props() {
                    if let StoreVal::Handle(h) = &p.value {
                        self.counts[h.slot() as usize] += 1;
                    }
                }
            }
        }
        Some(())
    }
}

impl StorePool {
    /// An external holder can only add to this mark if a referenced
    /// slot still names a value the first drain did not reach.
    fn untraced(&self, known: impl Fn(Value) -> bool, stop: &mut impl FnMut() -> bool) -> Option<Vec<u32>> {
        let mut untraced = Vec::new();
        for (i, &v) in (0..).zip(&self.values) {
            if stop() { return None; }
            // A dropped handle can leave a zero-count slot until the next
            // reclaim. Its former value may already have been swept.
            if v != Value::NIL && self.counts.load(i) > 0 && !known(v) {
                untraced.push(i);
            }
        }
        Some(untraced)
    }
}

impl Vm {
    /// Count what the strings of each region without a mark own. All that
    /// a region names is its own or a symbol it keeps, so a later round
    /// that reaches it needs none of its values as roots.
    fn count_region_owners(&self, owners: &mut Owners, slots: usize, marks: &[bool],
                           stop: &mut impl FnMut() -> bool) -> Option<()> {
        for (id, region) in self.regions.iter().enumerate() {
            if stop() { return None; }
            let Some(region) = region else { continue };
            if marks.get(id) == Some(&true) { continue; }
            for object in &region.objects {
                if stop() { return None; }
                if let data::Object::String(s) | data::Object::RawString(s) = object {
                    owners.count(s.properties.runs(), slots, stop)?;
                }
            }
        }
        Some(())
    }
    /// Only appends to this mark's private roots. An idle mark may
    /// discard the counts and roots together on the first pending key.
    /// The verifier supplies two false predicates and no region marks,
    /// counting every object and region independently of the mark.
    pub(crate) fn external_store_roots(&self, pending: &mut Vec<Value>, known: impl Fn(Value) -> bool,
                                       marked: impl Fn(usize) -> bool, region_marks: &[bool],
                                       mut stop: impl FnMut() -> bool) -> Option<()> {
        let pool = &self.store_pool;
        if pool.allocated_slots() == 0 { return Some(()); }
        let untraced = pool.untraced(known, &mut stop)?;
        if untraced.is_empty() { return Some(()); }
        let mut owners = Owners::default();
        let slots = pool.values.len();
        for i in 0..self.objects.len() {
            if stop() { return None; }
            if marked(i) { continue; }
            match self.objects.get(i) {
                Some(data::Object::Buffer(b)) if b.base == Value::NIL => {
                    owners.count(b.store().props(), slots, &mut stop)?;
                }
                Some(data::Object::ByteBuffer(b)) => {
                    owners.count(b.store().props(), slots, &mut stop)?;
                    for view in b.held.as_deref().into_iter().chain(b.shown()) {
                        owners.count(view.store().props(), slots, &mut stop)?;
                    }
                }
                Some(data::Object::String(s) | data::Object::RawString(s)) => {
                    owners.count(s.properties.runs(), slots, &mut stop)?;
                }
                _ => {}
            }
        }
        self.count_region_owners(&mut owners, slots, region_marks, &mut stop)?;
        for i in untraced {
            if stop() { return None; }
            if pool.counts.load(i) > owners.counts.get(i as usize).copied().unwrap_or(0) {
                pending.push(pool.values[i as usize]);
            }
        }
        Some(())
    }
}
