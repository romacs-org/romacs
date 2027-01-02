//! What the reverse keymap lookup (`src/where_is.rs`) reads of the VM.
use super::{Fault, Kind as Type, Leaf, Value, data};
use crate::hash::{HashTable, Test, Weakness};
use crate::list_index::Kind;
use crate::table::watch::Watch;

/// The symbols a scan of an index's reads between two polls.
const SLOTS_A_POLL: usize = 1 << 10;

/// A count that only grows, as a fixnum to compare.
fn count(n: u64) -> Value {
    Value::expect_fixnum(n & 0x0fff_ffff_ffff_ffff)
}

impl Leaf<'_> {
    /// `current-global-map`.
    pub(crate) fn global_map(&mut self) -> Value {
        self.vm.ensure_keymaps();
        self.vm.var(self.vm.names["#:vm2-global-keymap"])
    }
    /// An empty hash table that keeps an entry while something else holds its
    /// key, whatever the entry itself refers to.
    pub(crate) fn weak_table(&mut self, test: Test) -> Value {
        let table = HashTable::new(test, Weakness::Key, 8);
        self.vm.allocate_object(data::Object::HashTable(Box::new(table)))
    }
    pub(crate) fn table_put(&mut self, table: Value, key: Value, value: Value) -> std::result::Result<(), Fault> {
        self.vm.declaration_hash_put(table, key, value).map_err(Fault::Error)
    }
    /// Watch CELLS for the reverse index: a store into one makes
    /// `where_is_stores` another.
    pub(crate) fn watch_where_is(&mut self, cells: &[Value]) {
        self.vm.change_watches(Kind::WhereIs, cells.iter().copied(), Watch::watch);
    }
    /// How many stores the cells the reverse index watches have taken.
    pub(crate) fn where_is_stores(&self) -> Value {
        let kind = Kind::WhereIs as usize;
        count(self.vm.conses.watch.stores(kind).wrapping_add(self.vm.objects.watch.stores(kind)))
    }
    /// The symbols a walk tells a keymap, a menu item, an autoload and a
    /// Unicode property table by, nil for one not interned.
    pub(crate) fn keymap_markers(&self) -> [Value; 4] {
        let keymap = self.vm.known_slot_peek(crate::known::Known::Keymap).map_or(Value::NIL, |slot| Value::reference(slot + 1, 7));
        let [menu_item, autoload, uniprop] = ["menu-item", "autoload", "char-code-property-table"].map(|name| self.obarray_lookup(name).unwrap_or(Value::NIL));
        [keymap, menu_item, autoload, uniprop]
    }
    /// Whether SYMBOL's function is a list or a symbol, which alone may make
    /// it a prefix.
    pub(crate) fn names_another(&self, symbol: Value) -> bool {
        self.symbol_function(symbol).is_ok_and(|function| function != Value::NIL && matches!(self.kind(function), Type::Cons | Type::Symbol | Type::SymbolWithPos))
    }
    /// Whether only what refers to SYMBOL, with its function, keeps it: no
    /// obarray of the VM's does.
    pub(crate) fn symbol_reclaimable(&self, symbol: Value) -> bool {
        symbol.index_if(7).and_then(|n| n.checked_sub(1)).is_some_and(|slot| self.vm.reclaimable(slot))
    }
    /// SYMBOLS, t or bare ones, as a vector that holds none of them: each by
    /// the number of its slot, which outlives it, and t, which may have none
    /// yet, as itself.
    pub(crate) fn symbol_slots(&mut self, symbols: &[Value]) -> std::result::Result<Value, Fault> {
        let number = |symbol: &Value| symbol.index_if(7).and_then(|n| n.checked_sub(1)).map_or(*symbol, Value::expect_fixnum);
        let mut slots = Vec::with_capacity(symbols.len());
        for symbols in symbols.chunks(SLOTS_A_POLL) {
            self.map_poll()?;
            slots.extend(symbols.iter().map(number));
        }
        Ok(self.vector_from(slots))
    }
    /// Whether FOUND is true of one of SLOTS (`symbol_slots`), asked in order.
    fn any_slot(&mut self, slots: Value, mut found: impl FnMut(&Self, Value) -> bool) -> std::result::Result<bool, Fault> {
        for from in (0..self.vector_len(slots)?).step_by(SLOTS_A_POLL) {
            self.map_poll()?;
            let slots = self.vector_slots(slots).unwrap_or_default();
            if slots.iter().skip(from).take(SLOTS_A_POLL).any(|&slot| found(self, slot)) { return Ok(true); }
        }
        Ok(false)
    }
    /// Whether one of SLOTS (`symbol_slots`) names another (`names_another`).
    pub(crate) fn any_names_another(&mut self, slots: Value) -> std::result::Result<bool, Fault> {
        self.any_slot(slots, |cx, slot| cx.names_another(slot.index_value().map_or(slot, |slot| Value::reference(slot + 1, 7))))
    }
    /// How many times the function cells of SLOTS (`symbol_slots`) were
    /// written, or a slot was given another symbol: each one's version only
    /// grows, so equal sums are neither.
    pub(crate) fn function_versions(&mut self, slots: Value) -> std::result::Result<Value, Fault> {
        let mut versions = 0_u64;
        self.any_slot(slots, |cx, slot| {
            // t has a slot only once something is stored there.
            let slot = slot.index_value().or_else(|| cx.vm.names.get("t").copied());
            versions = versions.wrapping_add(slot.and_then(|slot| cx.vm.slots.get(slot)).map_or(0, |slot| slot.version));
            false
        })?;
        Ok(count(versions))
    }
    /// How many times any function cell was written.
    pub(crate) fn function_writes(&self) -> Value {
        count(self.vm.world_version)
    }
}
