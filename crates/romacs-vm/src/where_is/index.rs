//! The reverse index of a keymap: each binding reachable from it with its
//! key sequences, kept while nothing the walk that found them read changed.
//!
//! A walk reads three things. Conses, vectors and char-tables are watched
//! (`Kind::WhereIs`), so a raw `setcdr` counts as a `define-key` does. A
//! symbol's function may make it a prefix: once any function cell is
//! written, the index stands if no symbol that named something was and no
//! other names anything now. `meta-prefix-char` is compared, and so are the
//! symbols that mark an item, an autoload or a keymap: `unintern` can make
//! each another.
//!
//! Lisp never holds an index's own sequences, and a lookup under way holds no
//! others: Lisp gets a new copy of each key (`query::given`).
//!
//! Nothing here keeps a keymap Lisp dropped, though an index that no longer
//! stands is there until the next lookup. The indexes are held by a weak table
//! keyed by their keymaps, an index's sequences by one keyed by their bindings.
//! Symbols are held by number, as an uninterned one may name a keymap, and a
//! keymap with an event that leads to one, or may come to, gets no index
//! (`plain`).
use super::{Chain, Eql, Faulty, Wrappers, bound, eql_key, gather, keyelt, keymap_loaded, mouse_prefix, unwrapped, variable};
use crate::hash::Test;
use crate::prim::{Fault, Kind, Leaf};
use crate::quit::{KERNEL_CHUNK, Steps};
use crate::{HashMap, HashSet, Value};

/// The internal symbol whose value cell holds the indexes, so the collector
/// traces and forwards them like any symbol's value: (STORES . INDEXES), the
/// indexes of use while the cells they watch have taken STORES stores.
const INDEXES: &str = "#:vm2-where-is-cache";
/// The conses `map_resolve` reads of a function that is a list: an
/// autoload's `(autoload FILE DOC INTERACTIVE KEYMAP)`.
const AUTOLOAD_CELLS: usize = 5;
/// The conses `unwrapped` reads of `(menu-item NAME DEFN . PROPERTIES)`.
const ITEM_CELLS: usize = 3;

fn push_cells(cx: &Leaf<'_>, cells: &mut Vec<Value>, mut list: Value, count: usize) {
    for _ in 0..count {
        let Some((_, rest)) = cx.pair(list) else { break };
        cells.push(list);
        list = rest;
    }
}

/// What a walk of the keymaps reachable from one may read: every cell of
/// their structure, shadowed or not, and every symbol in place of a keymap.
#[derive(Default)]
struct Reads {
    cells: Vec<Value>,
    /// The symbols whose function is a list or another symbol.
    names: Vec<Value>,
    /// The others: a command may be redefined, as long as it stays one.
    commands: Vec<Value>,
    /// The keymaps, vectors, char-tables, menu items and symbols met, each
    /// read once however many refer to it.
    met: HashSet<u64>,
    /// The conses of the lists read, each of which ends: keymaps may share a
    /// tail. Not in `met`, as one may be a menu item too.
    spines: HashSet<u64>,
    /// The keymaps still to read.
    queue: Vec<Value>,
    steps: Steps,
}
/// Why a read stopped: at what an index cannot keep, which a walk without one
/// answers for, or at a C-g, which ends the lookup.
enum Halt { Unkept, Quit(Fault) }
type Read = std::result::Result<(), Halt>;

/// Whether an index may hold the event EVENT of a keymap's list: a character
/// or an interned symbol. Any other may keep a keymap: a menu's string by a
/// text property, a cons, a range even, by what Lisp stores in it later. The
/// ranges of a char-table are conses the walk makes, which Lisp never holds.
fn plain(cx: &Leaf<'_>, event: Value) -> bool {
    match cx.kind(event) {
        Kind::Symbol => !cx.symbol_reclaimable(event),
        kind => kind == Kind::Integer,
    }
}
impl Reads {
    /// None when no index of MAP can be kept.
    fn of(cx: &mut Leaf<'_>, map: Value) -> Faulty<Option<Self>> {
        let (wrappers, mut reads) = (Wrappers::new(cx), Self::default());
        reads.keymap(map);
        while let Some(map) = reads.queue.pop() {
            match reads.spine(cx, wrappers, map) {
                Ok(()) => {}
                Err(Halt::Unkept) => return Ok(None),
                Err(Halt::Quit(fault)) => return Err(fault),
            }
        }
        Ok(Some(reads))
    }
    fn step(&mut self, cx: &mut Leaf<'_>) -> Read {
        cx.map_step(&mut self.steps).map_err(Halt::Quit)
    }
    fn keymap(&mut self, map: Value) {
        if self.met.insert(map.0) { self.queue.push(map); }
    }
    /// The list MAP, to its end, the keymap it inherits from or a tail read
    /// before, and then, as it does end, its elements.
    fn spine(&mut self, cx: &mut Leaf<'_>, wrappers: Wrappers, map: Value) -> Read {
        let (mut tail, mut chain, first) = (map, Chain::new(map), self.cells.len());
        while let Some((_, rest)) = cx.pair(tail).filter(|_| !self.spines.contains(&tail.0)) {
            self.step(cx)?;
            chain.advance(rest).map_err(|_| Halt::Unkept)?;
            self.cells.push(tail);
            tail = rest;
            if cx.pair(tail).is_some_and(|(head, _)| cx.map_is_head(head)) { break; }
        }
        for cell in first..self.cells.len() {
            self.step(cx)?;
            self.spines.insert(self.cells[cell].0);
            if let Some((element, _)) = cx.pair(self.cells[cell]) { self.element(cx, wrappers, element)?; }
        }
        self.definition(cx, tail)
    }
    fn element(&mut self, cx: &mut Leaf<'_>, wrappers: Wrappers, element: Value) -> Read {
        match cx.kind(element) {
            Kind::Cons => {
                let Some((head, binding)) = cx.pair(element) else { return Ok(()) };
                if cx.map_is_head(head) { self.keymap(element); return Ok(()); }
                if !plain(cx, head) { return Err(Halt::Unkept); }
                self.cells.push(element);
                self.binding(cx, wrappers, binding)
            }
            Kind::Vector => {
                if !self.met.insert(element.0) { return Ok(()); }
                self.cells.push(element);
                cx.vector_values(element).map_err(|_| Halt::Unkept)?.into_iter().try_for_each(|binding| self.binding(cx, wrappers, binding))
            }
            Kind::CharTable => self.char_table(cx, wrappers, element),
            _ => self.definition(cx, element),
        }
    }
    fn char_table(&mut self, cx: &mut Leaf<'_>, wrappers: Wrappers, mut table: Value) -> Read {
        while table != Value::NIL && self.met.insert(table.0) {
            self.cells.push(table);
            // A walk decodes the strings of a Unicode property table.
            if cx.is_uniprop(table) { return Err(Halt::Unkept); }
            let bindings = cx.map_table_bindings(table, &mut self.steps).map_err(Halt::Quit)?;
            for binding in bindings { self.binding(cx, wrappers, binding)?; }
            table = cx.map_table_parent(table);
        }
        Ok(())
    }
    /// BINDING and what it wraps, as `keyelt` reads them.
    fn binding(&mut self, cx: &mut Leaf<'_>, wrappers: Wrappers, binding: Value) -> Read {
        let mut object = binding;
        loop {
            self.step(cx)?;
            let inner = unwrapped(cx, wrappers, object);
            if inner.is_some() && !self.met.insert(object.0) { return Ok(()); }
            push_cells(cx, &mut self.cells, object, ITEM_CELLS);
            let Some((inner, _)) = inner else { return self.definition(cx, object) };
            object = inner;
        }
    }
    /// VALUE, which may be a keymap or a symbol that names one.
    fn definition(&mut self, cx: &mut Leaf<'_>, value: Value) -> Read {
        if value == Value::NIL { return Ok(()); }
        match cx.kind(value) {
            Kind::Symbol => self.symbol(cx, value),
            // `symbols-with-pos-enabled` decides what it is `eq` to.
            Kind::SymbolWithPos => Err(Halt::Unkept),
            _ => {
                if cx.pair(value).is_some_and(|(head, _)| cx.map_is_head(head)) { self.keymap(value); }
                Ok(())
            }
        }
    }
    /// SYMBOL and its aliases, each once, to the function at their end.
    fn symbol(&mut self, cx: &mut Leaf<'_>, mut symbol: Value) -> Read {
        while self.met.insert(symbol.0) {
            self.step(cx)?;
            if !cx.names_another(symbol) {
                self.commands.push(symbol);
                break;
            }
            self.names.push(symbol);
            let function = cx.symbol_function(symbol).map_err(|_| Halt::Unkept)?;
            if cx.kind(function) != Kind::Symbol {
                push_cells(cx, &mut self.cells, function, AUTOLOAD_CELLS);
                return self.definition(cx, function);
            }
            symbol = function;
        }
        Ok(())
    }
}

/// The indexes of use now: none once a watched cell took a store.
fn indexes(cx: &mut Leaf<'_>) -> Value {
    let stores = cx.where_is_stores();
    if let Some((at, indexes)) = cx.hidden_value_if_bound(INDEXES).and_then(|cache| cx.pair(cache))
        && at == stores
    {
        return indexes;
    }
    let indexes = cx.weak_table(Test::Eq);
    let cache = cx.cons(stores, indexes);
    cx.set_hidden_value(INDEXES, cache);
    indexes
}

/// The table of INDEX, [WRITES NAMES VERSIONS COMMANDS VERSIONS TABLE
/// META-PREFIX . MARKERS], unless a symbol's function, another META-PREFIX or
/// other MARKERS (`keymap_markers`) make another walk of it. NAMES and
/// COMMANDS, symbols by number (`symbol_slots`), had their VERSIONS, and
/// COMMANDS named nothing, when function cells had taken WRITES writes in all,
/// the one compare most lookups need.
/// An index holds its markers, so no new symbol takes an uninterned one's
/// place in memory.
fn current(cx: &mut Leaf<'_>, index: Value, meta_prefix: Value, markers: [Value; 4]) -> Faulty<Option<Value>> {
    let Some(&[writes, names, of_names, commands, of_commands, table, of_meta_prefix, ref of_markers @ ..]) = cx.vector_slots(index) else { return Ok(None) };
    if meta_prefix != of_meta_prefix || *of_markers != markers { return Ok(None); }
    let now = cx.function_writes();
    if writes != now {
        if cx.function_versions(names)? != of_names { return Ok(None); }
        let redefined = cx.function_versions(commands)?;
        if redefined != of_commands {
            if cx.any_names_another(commands)? { return Ok(None); }
            cx.vector_set(index, Value::expect_fixnum(4), redefined)?;
        }
        cx.vector_set(index, Value::expect_fixnum(0), now)?;
    }
    Ok(Some(table))
}

/// MAP's table (`current`), by one walk of it: from each binding, menus aside
/// and indirection followed, to (TYPED . ALL). ALL is its key sequences; TYPED
/// is nil until asked for (`typed`). While the index stands its keymap holds
/// every binding, so the weak table loses none.
fn walked(cx: &mut Leaf<'_>, map: Value) -> Faulty<Value> {
    // The bindings in the order first met.
    let mut slots: HashMap<Eql, usize> = HashMap::default();
    let mut groups: Vec<(Value, Vec<Value>)> = Vec::new();
    let (wrappers, mut steps) = (Wrappers::new(cx), Steps::default());
    for (binding, sequence) in bound(cx, &[map], false, |cx, binding| keyelt(cx, wrappers, binding).map(Some))? {
        cx.map_step(&mut steps)?;
        let slot = *slots.entry(eql_key(cx, binding)).or_insert_with(|| { groups.push((binding, Vec::new())); groups.len() - 1 });
        groups[slot].1.push(sequence);
    }
    let table = cx.weak_table(Test::Eql);
    for (binding, all) in groups {
        cx.map_step(&mut steps)?;
        let all = cx.vector_from(all);
        let rows = cx.cons(Value::NIL, all);
        cx.table_put(table, binding, rows)?;
    }
    Ok(table)
}

/// A new index of MAP (`current`) and its table, or None when none can be
/// kept. A C-g ends it with nothing kept but watches.
fn built(cx: &mut Leaf<'_>, map: Value, meta_prefix: Value, markers: [Value; 4]) -> Faulty<Option<(Value, Value)>> {
    let Some(Reads { cells, names, commands, .. }) = Reads::of(cx, map)? else { return Ok(None) };
    let table = walked(cx, map)?;
    for cells in cells.chunks(KERNEL_CHUNK) {
        cx.map_poll()?;
        cx.watch_where_is(cells);
    }
    let writes = cx.function_writes();
    let (names, commands) = (cx.symbol_slots(&names)?, cx.symbol_slots(&commands)?);
    let (of_names, of_commands) = (cx.function_versions(names)?, cx.function_versions(commands)?);
    let index = [&[writes, names, of_names, commands, of_commands, table, meta_prefix][..], &markers[..]].concat();
    Ok(Some((cx.vector_from(index), table)))
}

/// The table of the keymap MAP, walked only when no index of it is current.
/// None when none can be kept: what MAP reads is not watched, or its meta
/// prefix may be a menu's, which the sequences no longer tell.
fn table(cx: &mut Leaf<'_>, map: Value) -> Faulty<Option<Value>> {
    let meta_prefix = variable(cx, "meta-prefix-char")?;
    if meta_prefix.integer_value().is_none() { return Ok(None); }
    let (markers, held) = (cx.keymap_markers(), indexes(cx));
    let index = cx.completion_hash_find(held, map)?.map_or(Value::NIL, |(_, index)| index);
    if let Some(table) = current(cx, index, meta_prefix, markers)? { return Ok(Some(table)); }
    let (kept, table) = built(cx, map, meta_prefix, markers)?.unzip();
    if kept.is_some() || index != Value::NIL { cx.table_put(held, map, kept.unwrap_or(Value::NIL))?; }
    Ok(table)
}

/// Of ROWS, (TYPED . ALL), TYPED: those of ALL under no mouse or menu prefix,
/// found once.
fn typed(cx: &mut Leaf<'_>, rows: Value, typed: Value, all: Value) -> Faulty<Value> {
    if typed != Value::NIL { return Ok(typed); }
    let (mut typed, mut steps) = (Vec::new(), Steps::default());
    for sequence in cx.vector_values(all)? {
        cx.map_step(&mut steps)?;
        let events = cx.vector_values(sequence)?;
        if events.len() < 2 || !mouse_prefix(cx, &events)? { typed.push(sequence); }
    }
    let typed = cx.vector_from(typed);
    cx.setcar(rows, typed)?;
    Ok(typed)
}

/// The key sequences bound to DEFINITION, as `eql` tells it, in MAPS in
/// order, as a Lisp vector, or None when a map has no table: the indexes' own,
/// which Lisp may not get. NOMENUS leaves out those under a mouse or menu
/// prefix.
pub(super) fn sequences(cx: &mut Leaf<'_>, maps: &[Value], definition: Value, nomenus: bool) -> Faulty<Option<Value>> {
    let mut found = Vec::new();
    for &map in maps {
        cx.map_poll()?;
        let map = keymap_loaded(cx, map)?;
        let Some(table) = table(cx, map)? else { return Ok(None) };
        let Some((_, rows)) = cx.completion_hash_find(table, definition)? else { continue };
        let Some((kept, all)) = cx.pair(rows) else { continue };
        found.push(if nomenus { typed(cx, rows, kept, all)? } else { all });
    }
    if let &[only] = &found[..] { return Ok(Some(only)); }
    let (mut sequences, mut steps) = (Vec::new(), Steps::default());
    for rows in found {
        // A keymap with the definition in its menus alone has none to gather.
        cx.map_step(&mut steps)?;
        let rows = cx.vector_values(rows)?;
        gather(cx, &mut steps, &mut sequences, rows)?;
    }
    Ok(Some(cx.vector_from(sequences)))
}

#[cfg(test)]
mod tests {
    use super::super::{Reached, accessible, candidates, check_ends, elements};
    use super::*;
    use crate::Vm;
    use crate::quit::query_polls::{count, press};

    type Loop = fn(&mut Leaf<'_>, Value) -> Faulty<()>;

    /// A press already counted ends each loop that grows with a keymap at its
    /// own poll: over a long list or a long vector of bindings, what an index
    /// reads, the check that its lists end and the walk, the pick of the
    /// sequences typed and the read of a list of them. With no press each runs
    /// to its end.
    #[test]
    fn a_press_ends_each_loop_over_a_keymap() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        let signal = std::sync::Arc::new(crate::quit::QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        let [list, vector, sequences] = ["(cons 'keymap (make-list 5000 (cons ?a 'c)))", "(list 'keymap (make-vector 5000 'c))", "(make-vector 5000 [?a ?b])"]
            .map(|source| vm.eval_source_raw(source).unwrap());
        vm.enter_busy();
        let quit = vm.intern("quit");
        let loops: [(&str, Value, Loop); 6] = [
            ("read of a list", list, |cx, map| Reads::of(cx, map).map(drop)),
            ("read of a vector", vector, |cx, map| Reads::of(cx, map).map(drop)),
            ("check of a list", list, |cx, map| check_ends(cx, &mut Steps::default(), &mut HashMap::default(), map)),
            ("walk of a vector", vector, |cx, map| accessible(cx, Some(Reached { keys: Vec::new(), map }), 0).map(drop)),
            ("pick of the typed", sequences, |cx, all| { let rows = cx.cons(Value::NIL, all); typed(cx, rows, Value::NIL, all).map(drop) }),
            ("read of the sequences found", list, |cx, found| elements(cx, found).map(drop)),
        ];
        for (name, over, run) in loops {
            assert!(run(&mut Leaf::new(&mut vm), over).is_ok(), "{name}");
            assert!(signal.interrupt(), "a busy evaluator takes the press");
            assert!(matches!(run(&mut Leaf::new(&mut vm), over), Err(Fault::Signal(condition, _)) if condition == quit), "{name} went on");
        }
    }

    /// Nor do the sequences of many keymaps hold C-g off while they are put
    /// together: one keymap 200 times over, whose index stands, has 40,000.
    #[test]
    fn a_press_ends_the_join_of_what_many_keymaps_bind() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.enter_busy();
        let (signal, command) = (vm.quit_signal(), vm.intern("c"));
        let maps = [vm.eval_source_raw("(list 'keymap (make-vector 200 'c))").unwrap(); 200];
        let mut join = || {
            let mut cx = Leaf::new(&mut vm);
            let found = sequences(&mut cx, &maps, command, false).ok()?.expect("an index");
            cx.vector_len(found).ok()
        };
        assert_eq!(join(), Some(40_000));
        // Each keymap has a poll of its own, and the join one each 1,024 of
        // the keymaps and sequences.
        for at in [201, 239] { assert_eq!(press(&signal, at, &mut join), (None, at)); }
        assert_eq!(count(None, join), (Some(40_000), 239));
    }

    /// Nor do many keymaps that bind it in a menu alone, each of which has no
    /// sequence to give a first key.
    #[test]
    fn a_press_ends_the_join_of_what_many_menus_bind() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.enter_busy();
        let (signal, command) = (vm.quit_signal(), vm.intern("c"));
        let maps = [vm.eval_source_raw("(list 'keymap (list 'menu-bar 'keymap (cons ?a 'c)))").unwrap(); 2048];
        let mut join = || {
            let mut cx = Leaf::new(&mut vm);
            let found = sequences(&mut cx, &maps, command, true).ok()?.expect("an index");
            cx.vector_len(found).ok()
        };
        assert_eq!(join(), Some(0));
        for at in [2049, 2050] { assert_eq!(press(&signal, at, &mut join), (None, at)); }
        assert_eq!(count(None, join), (Some(0), 2050));
    }

    /// A vector and a menu item many refer to are read and watched once, and
    /// none is before the list they are in is known to end.
    #[test]
    fn a_shared_vector_is_read_once_and_after_its_list() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        let parts = vm.eval_source_raw("(let* ((shared (make-vector 5000 (list 'menu-item \"Item\" 'c))) (circle (cons 'keymap (make-list 200 shared))))
                                          (setcdr (nthcdr 200 circle) (cdr circle))
                                          (vector (cons 'keymap (make-list 200 shared)) circle))").unwrap();
        let command = vm.intern("c");
        let cx = &mut Leaf::new(&mut vm);
        let [map, circle] = cx.vector_values(parts).ok().expect("a vector")[..] else { panic!("two parts") };
        let (reads, reading) = count(None, || Reads::of(cx, map).ok().flatten().expect("what an index reads"));
        let (found, refusing) = count(None, || candidates(cx, &[circle], command, false, true));
        assert!(matches!(found, Err(Fault::Error(message)) if message == "circular keymap"));
        // The list has 201 conses, and the item three. The polls are one each
        // 1,024 slots, and for the circle only those the index and the walk
        // have for a keymap.
        assert_eq!((reads.cells.len(), reading, refusing), (205, 5, 2));
    }

    /// A tail that keymaps share is read, watched and checked once: that of 200
    /// in one list, each with a binding of its own before it or none, or each
    /// in the one before. So it is when it leads back to the keymap all are in,
    /// or the last of them does.
    #[test]
    fn a_shared_tail_is_read_once() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        let command = vm.intern("c");
        let costs = [
            ("(setcdr root (cons (cons 'keymap tail) (cdr root)))", "(setcdr (nthcdr 1999 tail) root)"),
            ("(setcdr root (cons (cons 'keymap (cons (cons i 'c) tail)) (cdr root)))", "(setcdr (nthcdr 1999 tail) root)"),
            ("(setq root (cons 'keymap (cons root tail)))", "(setcdr first (cons root tail))"),
        ].map(|(add, close)| {
            let parts = vm.eval_source_raw(&format!("(let ((shared (lambda (circular)
                                                       (let* ((tail (make-list 2000 (cons ?a 'c))) (first (list 'keymap)) (root first) (i 0))
                                                         (while (< i 200) {add} (setq i (1+ i)))
                                                         (if circular {close})
                                                         root))))
                                                 (vector (funcall shared nil) (funcall shared t)))")).unwrap();
            let cx = &mut Leaf::new(&mut vm);
            let [map, circle] = cx.vector_values(parts).ok().expect("a vector")[..] else { panic!("two parts") };
            let [cells, of_circle] = [map, circle].map(|map| Reads::of(cx, map).ok().flatten().expect("what an index reads").cells.len());
            let (found, refusing) = count(None, || candidates(cx, &[circle], command, false, true));
            assert!(matches!(found, Err(Fault::Error(message)) if message == "circular keymap"));
            let (ends, checking) = count(None, || check_ends(cx, &mut Steps::default(), &mut HashMap::default(), map));
            assert!(ends.is_ok());
            (cells, of_circle, refusing, checking)
        });
        // The tail has 2,000 conses and as many bindings, and each keymap two
        // or three conses and bindings more; a poll for each 1,024 or so.
        assert_eq!(costs, [(4401, 4401, 9, 4), (4801, 4801, 10, 5), (4401, 4402, 8, 4)]);
    }

    /// The names of a keymap are followed once however many lead to it, and a
    /// press ends that: the first of 5,000 names, each the next one's, 200
    /// times over in a list, also in one that leads back into itself, and all
    /// of them. The walk of such a list follows each anew, and polls too.
    #[test]
    fn names_of_a_keymap_are_followed_once_and_a_press_ends_it() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        let parts = vm.eval_source_raw("(let ((names (list (make-symbol \"c\"))) (i 1) circle)
                                          (fset (car names) (list 'keymap))
                                          (while (< i 5000) (let ((name (make-symbol \"c\"))) (fset name (car names)) (setq names (cons name names) i (1+ i))))
                                          (setq circle (cons 'keymap (make-list 200 (car names))))
                                          (setcdr (nthcdr 200 circle) circle)
                                          (vector (cons 'keymap (make-list 200 (car names))) circle (cons 'keymap names)))").unwrap();
        vm.enter_busy();
        let (signal, quit) = (vm.quit_signal(), vm.intern("quit"));
        let lists = Leaf::new(&mut vm).vector_values(parts).ok().expect("a vector");
        let mut check = |map| match check_ends(&mut Leaf::new(&mut vm), &mut Steps::default(), &mut HashMap::default(), map) {
            Ok(()) => "ends",
            Err(Fault::Signal(condition, _)) if condition == quit => "quits",
            Err(_) => "is circular",
        };
        // Two steps for each name and two for each cons of the list.
        for (&list, wanted) in lists.iter().zip([("ends", 10), ("is circular", 10), ("ends", 24)]) {
            assert_eq!(count(None, || check(list)), wanted);
            for at in 1..=wanted.1 { assert_eq!(press(&signal, at, || check(list)), ("quits", at)); }
        }
        let mut walk = || accessible(&mut Leaf::new(&mut vm), Some(Reached { keys: Vec::new(), map: lists[0] }), 0).map_or(0, |reached| reached.len());
        assert_eq!(press(&signal, 1000, &mut walk), (0, 1000));
        assert_eq!(walk(), 1);
    }

    /// A press ends the read of a char-table's slots, and a walk over those
    /// with one value, which gives a single binding for them all.
    #[test]
    fn a_press_ends_each_loop_over_a_char_table() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        let parts = vm.eval_source_raw("(let ((filled (lambda (value)
                                                (let ((table (make-char-table 'keymap)) (i 1000))
                                                  (while (< i 6300) (aset table i (or value i)) (setq i (1+ i)))
                                                  (list 'keymap table)))))
                                          (vector (funcall filled nil) (funcall filled 'c)))").unwrap();
        vm.enter_busy();
        let signal = vm.quit_signal();
        let [map, uniform] = Leaf::new(&mut vm).vector_values(parts).ok().expect("a vector")[..] else { panic!("two parts") };
        let mut read = || Reads::of(&mut Leaf::new(&mut vm), map).is_ok_and(|reads| reads.is_some());
        // A step for each of some 5,600 slots, and one for each binding.
        assert_eq!(count(None, &mut read), (true, 10));
        for at in 1..=10 { assert_eq!(press(&signal, at, &mut read), (false, at)); }
        let mut walk = || accessible(&mut Leaf::new(&mut vm), Some(Reached { keys: Vec::new(), map: uniform }), 0).is_ok();
        for at in 1..=5 { assert_eq!(press(&signal, at, &mut walk), (false, at)); }
        assert!(walk());
    }
}
