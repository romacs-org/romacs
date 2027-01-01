//! Each cache and in-progress redisplay owns one reference to a palette.
//! The table itself stays on the VM thread, even during a nested redisplay.
use super::{FaceTable, Graph, layers_datums};
use crate::display::{DisplayState, ShownText, read_copy::ReadCopy};
use crate::{NameState, Value};
use romacs_face::{
    Attribute, AttrsBuilder, Base, BoundedDatum, Datum, LispGraph, NodeView,
    Slot as FaceSlot, Value as FaceValue,
};
use romacs_layout_input::FaceHandle;
use rustc_hash::{FxHashMap, FxHashSet};
use std::collections::BTreeMap;
use std::hash::{BuildHasher, Hash, Hasher};

fn float_bits(f: f64) -> u64 {
    if f.is_nan() { f64::NAN.to_bits() } else { f.to_bits() }
}

fn datum_eq(a: &Datum, b: &Datum) -> bool {
    match (a, b) {
        (Datum::Nil, Datum::Nil) | (Datum::T, Datum::T) => true,
        (Datum::Int(x), Datum::Int(y)) => x == y,
        (Datum::Float(x), Datum::Float(y)) => float_bits(*x) == float_bits(*y),
        (Datum::Str(x), Datum::Str(y)) | (Datum::Symbol(x), Datum::Symbol(y)) => x == y,
        (Datum::List(xs), Datum::List(ys)) => xs.len() == ys.len() && xs.iter().zip(ys).all(|(x, y)| datum_eq(x, y)),
        (Datum::Dotted(xs, xt), Datum::Dotted(ys, yt)) => {
            xs.len() == ys.len() && xs.iter().zip(ys).all(|(x, y)| datum_eq(x, y)) && datum_eq(xt, yt)
        }
        _ => false,
    }
}

fn datums_eq(a: &[BoundedDatum], b: &[BoundedDatum]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(x, y)| datum_eq(x, y))
}

fn eq_node_datum(graph: &Graph<'_>, node: u64, datum: &Datum) -> bool {
    match (graph.view(node), datum) {
        (NodeView::Nil, Datum::Nil) | (NodeView::T, Datum::T) => true,
        (NodeView::Int(a), Datum::Int(b)) => a == *b,
        (NodeView::Float(a), Datum::Float(b)) => float_bits(a) == float_bits(*b),
        (NodeView::Str(a), Datum::Str(b)) | (NodeView::Symbol(a), Datum::Symbol(b)) => a == &**b,
        (NodeView::Cons(..), Datum::List(items)) => {
            let mut cursor = node;
            for item in items {
                let NodeView::Cons(car, cdr) = graph.view(cursor) else { return false };
                if !eq_node_datum(graph, car, item) { return false; }
                cursor = cdr;
            }
            matches!(graph.view(cursor), NodeView::Nil)
        }
        (NodeView::Cons(..), Datum::Dotted(items, tail)) => {
            let mut cursor = node;
            for item in items {
                let NodeView::Cons(car, cdr) = graph.view(cursor) else { return false };
                if !eq_node_datum(graph, car, item) { return false; }
                cursor = cdr;
            }
            eq_node_datum(graph, cursor, tail)
        }
        _ => false,
    }
}

fn layers_eq_graph(graph: &Graph<'_>, layers: &[Value], key: &[BoundedDatum]) -> bool {
    layers.len() == key.len() && layers.iter().zip(key).all(|(v, d)| eq_node_datum(graph, v.0, d))
}

enum NodeHash { Ok, Invalid, Overflow }
enum LayerHash { Ok(u64), Invalid, Overflow }

fn hash_datum(datum: &Datum, state: &mut impl Hasher) {
    match datum {
        Datum::Nil => 0u8.hash(state),
        Datum::T => 1u8.hash(state),
        Datum::Int(i) => { 2u8.hash(state); i.hash(state); }
        Datum::Float(f) => { 3u8.hash(state); float_bits(*f).hash(state); }
        Datum::Str(s) => { 4u8.hash(state); (**s).hash(state); }
        Datum::Symbol(s) => { 5u8.hash(state); (**s).hash(state); }
        Datum::List(items) => {
            6u8.hash(state);
            for item in items { 1u8.hash(state); hash_datum(item, state); }
            0u8.hash(state);
        }
        Datum::Dotted(items, tail) => {
            6u8.hash(state);
            for item in items { 1u8.hash(state); hash_datum(item, state); }
            2u8.hash(state);
            hash_datum(tail, state);
        }
    }
}

fn hash_graph_node(
    graph: &Graph<'_>, node: u64, depth: usize, conses: &mut usize, bytes: &mut usize, state: &mut impl Hasher,
) -> NodeHash {
    const FAST_DEPTH: usize = 8;
    const FAST_CONSES: usize = 64;
    match graph.view(node) {
        NodeView::Nil => 0u8.hash(state),
        NodeView::T => 1u8.hash(state),
        NodeView::Int(i) => { 2u8.hash(state); i.hash(state); }
        NodeView::Float(f) => { 3u8.hash(state); float_bits(f).hash(state); }
        NodeView::Str(s) => {
            *bytes = bytes.saturating_add(s.len());
            if *bytes > romacs_face::datum::MAX_BYTES { return NodeHash::Invalid; }
            4u8.hash(state);
            s.hash(state);
        }
        NodeView::Symbol(s) => {
            *bytes = bytes.saturating_add(s.len());
            if *bytes > romacs_face::datum::MAX_BYTES { return NodeHash::Invalid; }
            5u8.hash(state);
            s.hash(state);
        }
        NodeView::Cons(..) => {
            if depth >= FAST_DEPTH { return NodeHash::Overflow; }
            6u8.hash(state);
            let mut cursor = node;
            while let NodeView::Cons(car, cdr) = graph.view(cursor) {
                *conses += 1;
                if *conses > FAST_CONSES { return NodeHash::Overflow; }
                1u8.hash(state);
                match hash_graph_node(graph, car, depth + 1, conses, bytes, state) {
                    NodeHash::Ok => {}
                    stop => return stop,
                }
                cursor = cdr;
            }
            if matches!(graph.view(cursor), NodeView::Nil) { 0u8.hash(state); } else {
                2u8.hash(state);
                return hash_graph_node(graph, cursor, depth + 1, conses, bytes, state);
            }
        }
        NodeView::Other(_) => return NodeHash::Invalid,
    }
    NodeHash::Ok
}

/// Cached handles for multi-layer or structured face references, keyed by
/// structural datum content rather than formatted strings.
#[derive(Default, romacs_snapshot::Snapshot)]
pub(super) struct LayeredCache {
    hasher: NameState,
    buckets: FxHashMap<u64, Vec<(Vec<BoundedDatum>, u32)>>,
}

impl LayeredCache {
    fn hash_datums(&self, datums: &[BoundedDatum]) -> u64 {
        let mut state = self.hasher.build_hasher();
        datums.len().hash(&mut state);
        for datum in datums { hash_datum(datum, &mut state); }
        state.finish()
    }

    fn hash_graph_layers(&self, graph: &Graph<'_>, layers: &[Value]) -> LayerHash {
        let mut state = self.hasher.build_hasher();
        layers.len().hash(&mut state);
        for layer in layers {
            let (mut conses, mut bytes) = (0, 0);
            match hash_graph_node(graph, layer.0, 0, &mut conses, &mut bytes, &mut state) {
                NodeHash::Ok => {}
                NodeHash::Invalid => return LayerHash::Invalid,
                NodeHash::Overflow => return LayerHash::Overflow,
            }
        }
        LayerHash::Ok(state.finish())
    }

    pub(super) fn lookup(&self, graph: &Graph<'_>, layers: &[Value]) -> Option<FaceHandle> {
        match self.hash_graph_layers(graph, layers) {
            LayerHash::Invalid => Some(FaceHandle(0)),
            LayerHash::Ok(hash) => self.buckets.get(&hash)
                .and_then(|bucket| bucket.iter().find(|(key, _)| layers_eq_graph(graph, layers, key)))
                .map(|&(_, handle)| FaceHandle(handle)),
            LayerHash::Overflow => {
                let Some(datums) = layers_datums(graph, layers) else { return Some(FaceHandle(0)) };
                let hash = self.hash_datums(&datums);
                self.buckets.get(&hash)
                    .and_then(|bucket| bucket.iter().find(|(key, _)| datums_eq(key, &datums)))
                    .map(|&(_, handle)| FaceHandle(handle))
            }
        }
    }

    pub(super) fn insert(&mut self, datums: Vec<BoundedDatum>, handle: FaceHandle) {
        let hash = self.hash_datums(&datums);
        let bucket = self.buckets.entry(hash).or_default();
        if let Some((_, stored)) = bucket.iter_mut().find(|(key, _)| datums_eq(key, &datums)) {
            *stored = handle.0;
        } else {
            bucket.push((datums, handle.0));
        }
    }
}

fn distinct_faces(table_len: usize, faces: impl Iterator<Item = u32>) -> usize {
    const STACK_WORDS: usize = 16;
    let words = table_len.div_ceil(64);
    let mut stack = [0u64; STACK_WORDS];
    let mut heap = Vec::new();
    let bits: &mut [u64] = if words <= STACK_WORDS {
        &mut stack[..words]
    } else {
        heap.resize(words, 0);
        &mut heap
    };
    let mut count = 0usize;
    let mut overflow = FxHashSet::default();
    for idx in faces {
        let word = (idx as usize) >> 6;
        if let Some(slot) = bits.get_mut(word) {
            let mask = 1u64 << (idx & 63);
            if *slot & mask == 0 {
                *slot |= mask;
                count += 1;
            }
        } else if overflow.insert(idx) {
            count += 1;
        }
    }
    count
}

/// A face table's id as the caches and the display code using the table
/// hold it, counted: `DisplayState` keeps the table while anything holds
/// its id, so a table a face change let go stays the same table for the
/// code still using it (a publication's Lisp, a nested frame). Only the id
/// is shared, never the table, which `DisplayState` alone owns.
#[derive(Clone, Debug, romacs_snapshot::Snapshot)]
pub(crate) struct TableRef {
    id: std::sync::Arc<u64>,
}

impl TableRef {
    pub(crate) fn id(&self) -> u64 {
        *self.id
    }
    /// Whether anything but `DisplayState`'s own ref holds the table.
    fn held(&self) -> bool {
        std::sync::Arc::strong_count(&self.id) > 1
    }
}

/// A remapping and the window parameters its filtered layers tested.
#[derive(romacs_snapshot::Snapshot)]
pub(super) struct Remapped {
    pub(super) revision: u64,
    pub(super) alist: BoundedDatum,
    /// The copied words are comparable only until a collection moves them.
    pub(super) collections: u64,
    pub(super) read: Option<ReadCopy>,
    pub(super) filters: Vec<(std::sync::Arc<str>, Option<romacs_face::Datum>)>,
    pub(super) table: TableRef,
}

/// Caches and nested redisplays hold counted ids. Dropping a cache frees
/// just the tables no one still uses, without a second list of retired ids.
#[derive(romacs_snapshot::Snapshot)]
pub(crate) struct Tables {
    pub(super) base: Base,
    /// The face primitives' interned symbols and slot indices.
    pub(crate) keys: crate::prim::FaceKeys,
    /// Absolute heights for function-valued `:height`, resolved at set time.
    pub(crate) heights: BTreeMap<String, i64>,
    pub(super) last_id: u64,
    live: Vec<(TableRef, FaceTable)>,
    /// Each frame's plain faces. Every terminal on it has its own palette.
    pub(super) by_frame: FxHashMap<(u64, Option<u64>), TableRef>,
    /// Eight most recently created remappings, keyed by revision, alist,
    /// window filter values and the table's frame.
    pub(super) remapped: Vec<Remapped>,
}

impl Default for Tables {
    fn default() -> Self {
        Self {
            base: Self::initial_base(),
            keys: crate::prim::FaceKeys::EMPTY,
            heights: BTreeMap::new(),
            last_id: 0,
            live: Vec::new(),
            by_frame: FxHashMap::default(),
            remapped: Vec::new(),
        }
    }
}

impl Tables {
    /// What lies beneath the default face before any frame sets it: every
    /// attribute absolute.
    fn initial_base() -> Base {
        let mut attrs = AttrsBuilder::default();
        for a in Attribute::ALL {
            let v = match a {
                Attribute::Family => FaceValue::Str("Liberation Mono".into()),
                Attribute::Foundry => FaceValue::Str("unspecified".into()),
                Attribute::Foreground | Attribute::DistantForeground => {
                    FaceValue::Str("#ffffff".into())
                }
                Attribute::Background => FaceValue::Str("#000000".into()),
                Attribute::Height => FaceValue::Height(romacs_face::Height::Absolute(150)),
                Attribute::Width | Attribute::Weight | Attribute::Slant => {
                    FaceValue::Symbol("normal".into())
                }
                _ => FaceValue::Bool(false),
            };
            attrs.set(a, FaceSlot::Set(v));
        }
        Base::new(attrs.build()).expect("absolute frame base")
    }

    pub(super) fn get(&self, table: &TableRef) -> &FaceTable {
        match self.live.iter().find(|(own, _)| std::sync::Arc::ptr_eq(&own.id, &table.id)) {
            Some((_, found)) => found,
            None => unreachable!("a table lives while its id is held"),
        }
    }

    pub(super) fn adopt(&mut self, table: FaceTable) -> TableRef {
        self.reap();
        let held = TableRef { id: std::sync::Arc::new(table.id) };
        self.live.push((held.clone(), table));
        held
    }

    pub(super) fn reap(&mut self) {
        self.live.retain(|(own, _)| own.held());
    }

    pub(in crate::display) fn clear(&mut self) {
        self.by_frame.clear();
        self.remapped.clear();
        self.reap();
    }

    pub(super) fn end_terminal(&mut self, session: u64) {
        self.by_frame.retain(|&(_, own), _| own != Some(session));
        self.reap();
    }

    pub(in crate::display) fn forget_window(&self, id: u64) {
        for (_, table) in &self.live { table.showing(id, None); }
    }

    /// Note how many distinct faces of its table WINDOW's whole text SHOWN
    /// shows, and that it shows none of any other table's
    /// (`FaceTable::shown`).
    pub(in crate::display) fn note_shown(&self, window: u64, shown: &ShownText) {
        let table_len = self.get(&shown.table).len();
        let faces = shown.text.face_runs.iter().map(|run| run.face)
            .chain(shown.region.iter().flat_map(super::super::region::Region::faces))
            .map(|face| face.0);
        let count = distinct_faces(table_len, faces);
        for (own, table) in &self.live {
            table.showing(window, (own.id() == shown.table.id()).then_some(count));
        }
    }
}

impl DisplayState {
    /// Whether TABLE takes more faces: it is under its limit or twice what
    /// its windows show (`FaceTable::shown`), or rows kept for the
    /// redisplay under way show in it (`shown_rows`).
    pub(super) fn table_serves(&self, table: &TableRef) -> bool {
        let faces = self.faces.get(table);
        faces.len() < FACE_TABLE_LIMIT || faces.len() < 2 * faces.shown.borrow().1
            || self.walks.values().any(|walk| walk.shows_in(table))
    }
}

/// More faces than a screen shows in a long while: a table past this, and
/// past twice what a window showed through it, is dropped, so one that
/// outlives many distinct merged faces stays small, and one a screen of
/// more faces than this fills is not made again at each redisplay
/// (`DisplayState::table_serves`).
const FACE_TABLE_LIMIT: usize = 4096;

#[cfg(test)]
mod table_tests {
    use super::{FACE_TABLE_LIMIT, TableRef};
    use crate::Vm;
    use romacs_layout_input::{Face, FaceHandle};

    #[test]
    fn a_remapped_string_can_change_in_place() {
        let mut vm = Vm::new();
        vm.set_gc_stress(0);
        vm.eval_source_raw(r##"(progn (setq ink (copy-sequence "#0000ff"))
            (setq face-remapping-alist (list (list 'default (list :foreground ink) 'default))))"##).unwrap();
        let colour = |vm: &mut Vm| {
            let window = vm.selected_window_value().unwrap();
            vm.shown_face(window, "default").unwrap().foreground
        };
        assert_eq!(colour(&mut vm), [0, 0, 255]);
        vm.eval_source_raw("(aset ink 1 ?f)").unwrap();
        assert_eq!(colour(&mut vm), [240, 0, 255]);
    }

    #[test]
    fn a_collection_keeps_the_remapped_table_and_refreshes_its_words() {
        let mut vm = Vm::new();
        vm.eval_source_raw("(setq face-remapping-alist '((default (:weight bold) default)))").unwrap();
        let table = |vm: &mut Vm| {
            let window = vm.selected_window_value().unwrap();
            vm.window_faces(window).unwrap().id()
        };
        let before = table(&mut vm);
        vm.collect_garbage();
        assert_eq!(table(&mut vm), before);
        let slot = vm.slot("face-remapping-alist");
        let alist = vm.variable_value(slot).unwrap();
        let entry = &vm.display_state.faces.remapped[0];
        assert_eq!(entry.collections, vm.gc.stats.collections);
        assert!(vm.reads_as(alist, entry.read.as_ref().unwrap()));
    }

    /// Distinct faces added to TABLE until it holds N.
    fn fill(vm: &Vm, table: &TableRef, n: usize) {
        let faces = vm.face_table(table);
        let default = faces.face(FaceHandle(0));
        for i in faces.len()..n {
            let [_, a, b, c] = u32::try_from(i).unwrap_or(u32::MAX).to_be_bytes();
            faces.add(Face { foreground: [a, b, c], ..default.clone() });
        }
    }

    /// A screen of more faces than the limit realizes them once, not at
    /// each redisplay: the table it filled serves on while a window shows
    /// them, until it holds twice what shows; once that text leaves view,
    /// the table goes.
    #[test]
    fn a_full_table_serves_while_a_window_shows_its_faces() {
        let mut vm = Vm::new();
        vm.set_gc_stress(0);
        let dense = FACE_TABLE_LIMIT + 1;
        let table = vm.display_faces().unwrap();
        fill(&vm, &table, dense);
        vm.face_table(&table).showing(1, Some(dense));
        assert_eq!(vm.display_faces().unwrap().id(), table.id(), "a screen's worth past the limit stays");
        fill(&vm, &table, 2 * dense);
        let next = vm.display_faces().unwrap();
        assert_ne!(next.id(), table.id(), "twice a screen's worth goes");
        fill(&vm, &next, dense);
        vm.face_table(&next).showing(1, Some(dense));
        assert_eq!(vm.display_faces().unwrap().id(), next.id(), "the dense text still shows");
        vm.face_table(&next).showing(1, Some(2));
        assert_ne!(vm.display_faces().unwrap().id(), next.id(), "a plain text in its place lets it go");
    }

    /// A face change lets the cached tables go: one nothing holds goes at once;
    /// one display code still holds stays the same table until it lets go, then
    /// goes when the next table is made (lanes/s2-send S8d).
    #[test]
    fn a_face_table_lives_while_held_and_no_longer() {
        let mut vm = Vm::new();
        vm.set_gc_stress(0);
        let unheld = vm.display_faces().unwrap().id();
        vm.display_state.faces_changed();
        assert!(!vm.display_state.faces.live.iter().any(|(own, _)| own.id() == unheld), "a table nothing holds goes with the cache");
        let held = vm.display_faces().unwrap();
        let handle = vm.named(vm.face_table(&held), "default").unwrap();
        vm.display_state.faces_changed();
        assert_eq!(vm.face_table(&held).face(handle), vm.face_table(&held).face(FaceHandle(0)), "the held table stays itself");
        let id = held.id();
        drop(held);
        let next = vm.display_faces().unwrap();
        assert_ne!(next.id(), id);
        assert!(!vm.display_state.faces.live.iter().any(|(own, _)| own.id() == id), "let go, it goes when the next table is made");
        // However often faces change between frames, only what is held stays.
        drop(next);
        for _ in 0..100 {
            let _table = vm.display_faces().unwrap();
            vm.display_state.faces_changed();
        }
        let [(last, _)] = vm.display_state.faces.live.as_slice() else { panic!("only the last table remains") };
        assert!(!last.held(), "the frame dropped its final hold");
        let retired = last.id();
        let next = vm.display_faces().unwrap();
        let [(kept, _)] = vm.display_state.faces.live.as_slice() else { panic!("the next table reaps the last") };
        assert_ne!(kept.id(), retired);
        assert!(kept.held() && kept.id() == next.id());
    }

    #[test]
    fn closing_a_terminal_releases_only_its_tables_on_every_frame() {
        let mut vm = Vm::new();
        vm.set_gc_stress(0);
        let frame = vm.painted_frame_id();
        let other = frame + 1;
        let plain = vm.frame_faces(frame).unwrap().id();
        let held = vm.plain_faces(frame, Some(1)).unwrap();
        let freed = vm.plain_faces(other, Some(1)).unwrap().id();
        let peer = vm.plain_faces(frame, Some(2)).unwrap().id();
        vm.display_state.faces.end_terminal(1);
        assert_eq!(vm.face_table(&held).id, held.id());
        assert!(!vm.display_state.faces.live.iter().any(|(t, _)| t.id() == freed));
        assert_eq!(vm.frame_faces(frame).unwrap().id(), plain);
        assert_eq!(vm.plain_faces(frame, Some(2)).unwrap().id(), peer);
        assert_ne!(vm.plain_faces(frame, Some(1)).unwrap().id(), held.id());
    }

    #[test]
    fn layered_cache_handles_plists_floats_dotted_multilayer_and_edge_cases() {
        let mut vm = Vm::new();
        vm.set_gc_stress(0);
        vm.eval_source_raw(
            r##"(progn
              (internal-make-lisp-face 'over-a)
              (internal-set-lisp-face-attribute 'over-a :background "#102030")
              (internal-make-lisp-face 'text-a)
              (internal-set-lisp-face-attribute 'text-a :foreground "#405060"))"##,
        ).unwrap();
        let table_ref = vm.display_faces().unwrap();
        let check = |vm: &Vm, layers: &[crate::Value]| {
            let table = vm.face_table(&table_ref);
            assert_eq!(vm.known_face(table, layers), None);
            vm.realize_face(table, layers);
            let hit = vm.known_face(table, layers).expect("realized face cached");
            assert_eq!(hit, vm.layers_face(table, layers));
            hit
        };

        let plist = vm.eval_source_raw(
            r##"'(:foreground "#aa1122" :height 1.2 :underline (:color "#334455" :style wave))"##,
        ).unwrap();
        let h_plist = check(&vm, &[plist]);
        let realized = vm.face_table(&table_ref).face(h_plist);
        assert_eq!(realized.foreground, [0xaa, 0x11, 0x22]);
        assert!(realized.pixel_size > vm.face_table(&table_ref).face(FaceHandle(0)).pixel_size);

        // +0.0, -0.0, +NaN, -NaN: Hash/Eq consistency and reflexivity.
        // Invalid :height attributes are skipped by `parse_anonymous`, realizing
        // default via `FaceTable::add` (FaceHandle(2) since `merged` starts empty
        // and `plist` took FaceHandle(1)), deduplicating 0.0/-0.0/NaN identically.
        let pos_zero_h = vm.eval_source_raw("'(:height 0.0)").unwrap();
        let neg_zero_h = vm.eval_source_raw("'(:height -0.0)").unwrap();
        let h_pos_h = check(&vm, &[pos_zero_h]);
        let h_neg_h = check(&vm, &[neg_zero_h]);
        assert_eq!(h_pos_h, FaceHandle(2));
        assert_eq!(h_neg_h, FaceHandle(2));
        assert_eq!(vm.face_table(&table_ref).face(h_pos_h), vm.face_table(&table_ref).face(FaceHandle(0)));

        let pos_zero_o = vm.eval_source_raw("'(:overline 0.0)").unwrap();
        let neg_zero_o = vm.eval_source_raw("'(:overline -0.0)").unwrap();
        let h_pos_o = check(&vm, &[pos_zero_o]);
        let h_neg_o = check(&vm, &[neg_zero_o]);
        assert_ne!(h_pos_o, FaceHandle(0));
        assert_eq!(h_pos_o, h_neg_o);

        let pos_nan = vm.eval_source_raw("(list :height (/ 0.0 0.0))").unwrap();
        let neg_nan = vm.eval_source_raw("(list :height (- (/ 0.0 0.0)))").unwrap();
        let h_nan = check(&vm, &[pos_nan]);
        assert_eq!(h_nan, FaceHandle(2));
        assert_eq!(vm.known_face(vm.face_table(&table_ref), &[neg_nan]), Some(h_nan));

        // Dotted pair and multi-layer combinations.
        let dotted = vm.eval_source_raw(r##"'(foreground-color . "#123456")"##).unwrap();
        let h_dotted = check(&vm, &[dotted]);
        assert_eq!(vm.face_table(&table_ref).face(h_dotted).foreground, [0x12, 0x34, 0x56]);

        let over = vm.eval_source_raw("'over-a").unwrap();
        let text = vm.eval_source_raw("'text-a").unwrap();
        let h_multi = check(&vm, &[over, text]);
        let f_multi = vm.face_table(&table_ref).face(h_multi);
        assert_eq!(f_multi.background, [0x10, 0x20, 0x30]);
        assert_eq!(f_multi.foreground, [0x40, 0x50, 0x60]);

        // Deep (>8) and wide (>64 conses) lists exercise LayerHash::Overflow fallback.
        let deep = vm.eval_source_raw("'((((((((((text-a))))))))))").unwrap();
        let h_deep = check(&vm, &[deep]);
        assert_eq!(vm.face_table(&table_ref).face(h_deep).foreground, [0x40, 0x50, 0x60]);
        let wide = vm.eval_source_raw("(append (make-list 70 'text-a) (list 'over-a))").unwrap();
        let h_wide = check(&vm, &[wide]);
        assert_eq!(vm.face_table(&table_ref).face(h_wide).foreground, [0x40, 0x50, 0x60]);

        // Circular list and unsupported datum return default without missing.
        let circular = vm.eval_source_raw("(let ((x (list 'text-a))) (setcdr x x) x)").unwrap();
        let vector = vm.eval_source_raw("[1 2 3]").unwrap();
        let table = vm.face_table(&table_ref);
        assert_eq!(vm.known_face(table, &[circular]), Some(FaceHandle(0)));
        assert_eq!(vm.known_face(table, &[vector]), Some(FaceHandle(0)));

        // In-place plist mutation misses stale entry and realizes new colour.
        let mutable = vm.eval_source_raw(r##"(setq mutable-face-spec (list :foreground (copy-sequence "#111111")))"##).unwrap();
        let h_old = check(&vm, &[mutable]);
        assert_eq!(vm.face_table(&table_ref).face(h_old).foreground, [0x11, 0x11, 0x11]);
        vm.eval_source_raw(r##"(setcar (cdr mutable-face-spec) "#229944")"##).unwrap();
        let h_new = check(&vm, &[mutable]);
        assert_ne!(h_new, h_old);
        assert_eq!(vm.face_table(&table_ref).face(h_new).foreground, [0x22, 0x99, 0x44]);
    }

    #[test]
    fn face_remapping_with_plists_and_floats_realizes_accurately() {
        let mut vm = Vm::new();
        vm.set_gc_stress(0);
        let window = vm.selected_window_value().unwrap();
        let base_size = vm.shown_face(window, "default").unwrap().pixel_size;
        vm.eval_source_raw(
            r##"(setq face-remapping-alist '((default (:foreground "#224466" :height 1.2) default)))"##,
        ).unwrap();
        let remapped = vm.shown_face(window, "default").unwrap();
        assert_eq!(remapped.foreground, [0x22, 0x44, 0x66]);
        assert!(remapped.pixel_size > base_size * 1.15);
    }

    #[test]
    fn face_tables_survive_snapshot_settle_and_copy() {
        let mut vm = Vm::new();
        vm.set_gc_stress(0);
        vm.eval_source_raw(
            r##"(progn
              (internal-make-lisp-face 'snap-a)
              (internal-set-lisp-face-attribute 'snap-a :foreground "#11aa22")
              (internal-make-lisp-face 'snap-b)
              (internal-set-lisp-face-attribute 'snap-b :background "#334455"))"##,
        ).unwrap();
        let table_ref = vm.display_faces().unwrap();
        let plist = vm.eval_source_raw(r##"'(:foreground "#abcdef" :height 1.2)"##).unwrap();
        let sym_a = vm.eval_source_raw("'snap-a").unwrap();
        let sym_b = vm.eval_source_raw("'snap-b").unwrap();

        let (h_named, h_band, h_plist, h_multi, added_face, h_added) = {
            let table = vm.face_table(&table_ref);
            let h_named = vm.named(table, "snap-a").unwrap();
            let h_band = vm.band_face(table, "snap-a", "mode-line").unwrap();
            vm.realize_face(table, &[plist]);
            vm.realize_face(table, &[sym_a, sym_b]);
            let h_plist = vm.known_face(table, &[plist]).unwrap();
            let h_multi = vm.known_face(table, &[sym_a, sym_b]).unwrap();
            let added = Face { foreground: [7, 8, 9], ..table.face(FaceHandle(0)) };
            let h_added = table.add(added.clone());
            table.showing(1, Some(5));
            (h_named, h_band, h_plist, h_multi, added, h_added)
        };

        let mut settle = romacs_snapshot::Settle::default();
        romacs_snapshot::Schema::settle(&mut vm.display_state.faces, &mut settle);
        assert!(settle.unsettled().is_empty(), "unsettled tables: {:?}", settle.unsettled());

        let copied = romacs_snapshot::Schema::copy(&vm.display_state.faces, &mut romacs_snapshot::Copier::new());
        let copied_ref = copied.by_frame[&(vm.painted_frame_id(), None)].clone();
        vm.display_state.faces = copied;
        let table = vm.face_table(&copied_ref);
        assert_eq!(vm.named(table, "snap-a"), Some(h_named));
        assert_eq!(vm.band_face(table, "snap-a", "mode-line"), Some(h_band));
        assert_eq!(vm.known_face(table, &[plist]), Some(h_plist));
        assert_eq!(vm.known_face(table, &[sym_a, sym_b]), Some(h_multi));
        assert_eq!(table.add(added_face), h_added);
        assert_eq!(table.shown.borrow().1, 5);
    }

    #[test]
    fn note_shown_counts_distinct_faces_across_small_dense_and_overflow_tables() {
        assert_eq!(super::distinct_faces(0, std::iter::empty()), 0);
        assert_eq!(super::distinct_faces(0, [3, 3, 7].into_iter()), 2);
        assert_eq!(super::distinct_faces(32, [0, 1, 1, 31, 0, 15].into_iter()), 4);
        assert_eq!(super::distinct_faces(64, [0, 63, 64, 64, u32::MAX, u32::MAX].into_iter()), 4);
        assert_eq!(super::distinct_faces(5000, (0..4500u32).chain(0..2000u32)), 4500);

        let mut vm = Vm::new();
        vm.set_gc_stress(0);
        let dense = FACE_TABLE_LIMIT + 10;
        let table_a = vm.display_faces().unwrap();
        fill(&vm, &table_a, dense);
        let table_b = vm.plain_faces(vm.painted_frame_id(), Some(99)).unwrap();
        vm.face_table(&table_b).showing(7, Some(12));

        let runs: Vec<_> = (0..u32::try_from(dense).unwrap())
            .chain(0..50u32)
            .map(|i| romacs_layout_input::FaceRun { bytes: (i as usize)..(i as usize + 1), face: FaceHandle(i) })
            .collect();
        let shown = crate::display::ShownText {
            text: romacs_layout_input::TextSlice { utf8: String::new(), face_runs: runs, raw: Vec::new(), extends: Vec::new() },
            start_byte: 0,
            point_byte: 0,
            faces: super::super::WindowFaces::new(vm.face_table(&table_a)),
            base: 0,
            range: 0..0,
            at_zv: true,
            table: table_a.clone(),
            merged: std::collections::HashMap::new(),
            segments: None,
            stretches: Vec::new(),
            images: Vec::new(),
            indicators: Vec::new(),
            prefixes: Vec::new(),
            strips: Vec::new(),
            blocks: Vec::new(),
            films: Vec::new(),
            wrap_flips: Vec::new(),
            marks: None,
            region: None,
        };
        vm.display_state.faces.note_shown(7, &shown);
        assert_eq!(vm.face_table(&table_a).shown.borrow().1, dense);
        assert_eq!(vm.face_table(&table_b).shown.borrow().1, 0);
        assert!(vm.display_state.table_serves(&table_a));
    }
}
