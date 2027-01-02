//! `Fwhere_is_internal` itself: which of the sequences bound to a
//! definition run it, in which order, and which is its first key.
use super::{candidates, elements, equal, integer, variable, Faulty, Stop, Walk, META, NON_META_MODIFIERS};
use crate::keymap::Walked;
use crate::prim::{Fault, Kind, Leaf};
use crate::quit::Steps;
use crate::{HashMap, Value};

/// `where-is-preferred-modifier` as modifier bits (`parse_solitary_modifier`).
fn preferred_modifier(cx: &mut Leaf<'_>) -> Faulty<i64> {
    let modifier = variable(cx, "where-is-preferred-modifier")?;
    if modifier == Value::NIL || cx.kind(modifier) != Kind::Symbol { return Ok(0); }
    Ok(match cx.symbol_name(modifier)?.as_str() {
        "A" | "alt" => 1 << 22,
        "s" | "super" => 1 << 23,
        "H" | "hyper" => 1 << 24,
        "S" | "shift" => 1 << 25,
        "C" | "ctrl" | "control" => 1 << 26,
        "M" | "meta" => META,
        "up" => 1,
        "down" => 2,
        "drag" => 4,
        "click" => 8,
        "double" => 16,
        "triple" => 32,
        _ => 0,
    })
}
/// `preferred_sequence_p`: 0 when EVENTS use a non-character or a modifier
/// other than MODIFIER and meta, 2 when they use MODIFIER, else 1.
fn preferred(events: &[Value], modifier: i64) -> u8 {
    let mut result = 1;
    for event in events {
        match event.integer_value().map(|c| c & NON_META_MODIFIERS) {
            Some(bits) if bits == modifier => result = 2,
            Some(0) => {}
            _ => return 0,
        }
    }
    result
}

/// A hash of a key sequence's EVENTS that `equal` sequences share, over all
/// of them: a character or a symbol by identity, any other event (a range,
/// a menu's string) as `sxhash-equal` hashes it.
fn sequence_hash(cx: &Leaf<'_>, events: &[Value]) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut hasher = rustc_hash::FxHasher::default();
    for &event in events {
        if event.tag() == 7 || event == Value::NIL || event == Value::TRUE {
            event.0.hash(&mut hasher);
        } else {
            event.integer_value().unwrap_or_else(|| cx.sxhash(event).integer_value().unwrap_or(0)).hash(&mut hasher);
        }
    }
    hasher.finish()
}
/// SEQUENCES without those `equal` to an earlier one: inherited keymaps
/// give a sequence more than once.
fn distinct(cx: &mut Leaf<'_>, sequences: impl IntoIterator<Item = Value>) -> Faulty<Vec<Value>> {
    let mut steps = Steps::default();
    let mut seen: HashMap<u64, Vec<Value>> = HashMap::default();
    let mut kept = Vec::new();
    for sequence in sequences {
        cx.map_step(&mut steps)?;
        let alike = seen.entry(sequence_hash(cx, &cx.vector_values(sequence)?)).or_default();
        if !alike.iter().try_fold(false, |seen, &other| Ok::<_, Fault>(seen || equal(cx, other, sequence)?))? {
            alike.push(sequence);
            kept.push(sequence);
        }
    }
    Ok(kept)
}

/// SEQUENCE as Lisp gets it, to keep or write to: a copy, its character
/// ranges too, which a walk makes anew.
fn given(cx: &mut Leaf<'_>, sequence: Value) -> Faulty<Value> {
    let mut events = cx.vector_values(sequence)?;
    for event in &mut events {
        if let Some((from, to)) = cx.pair(*event).filter(|(from, to)| from.integer_value().is_some() && to.integer_value().is_some()) {
            *event = cx.cons(from, to);
        }
    }
    Ok(cx.vector_from(events))
}

/// Where a query is.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Stage {
    /// Looking up what the definition is remapped to.
    Remap,
    /// Trying the definition's advertised bindings, those left in `later`.
    Advertised,
    /// Looking up the sequence at `at` of `pending`.
    Sequence,
    /// Looking up what `carried`, which that sequence runs, is remapped to.
    Remapped,
}
const STAGES: [Stage; 4] = [Stage::Remap, Stage::Advertised, Stage::Sequence, Stage::Remapped];

/// `Fwhere_is_internal` as it stands between two of its lookups.  Looking a
/// key sequence up applies menu filters, which are Lisp: the query is then
/// kept as `values` in the primitive's saved registers, and goes on from
/// them with the filter's result.  Nothing is found twice: the keymaps
/// searched, the sequences still to check and those found are the query's.
/// Those may be an index's own, and a filter may write to any key Lisp was
/// given: a sequence becomes Lisp's only in the answer (`given`).
///
/// A symbol with position is its bare symbol wherever a query takes one up,
/// its definition or a lookup's binding, while `symbols-with-pos-enabled`.
pub(crate) struct Query {
    definition: Value,
    firstonly: Value,
    noindirect: bool,
    no_remap: bool,
    /// The keymaps searched, a list.
    maps: Value,
    modifier: i64,
    stage: Stage,
    /// The sequences of this pass, a Lisp vector, and the next to look up.
    pending: Value,
    at: usize,
    /// The sequences of the commands remapped to the definition, a list,
    /// which make the second pass (`remapped`): a remapped command is not
    /// remapped again.
    later: Value,
    remapped: bool,
    /// The sequences found, newest first, a repeated one each time.
    found: Value,
    carried: Value,
}

/// What a query does next: look KEY up, or give its answer.
enum Next {
    Lookup(Value),
    Answer(Value),
}
impl Query {
    /// How many saved registers a query takes.
    pub(crate) const VALUES: usize = 13;
    pub(crate) fn new(cx: &mut Leaf<'_>, definition: Value, keymap: Value, firstonly: Value, noindirect: bool, no_remap: bool) -> Faulty<Self> {
        let maps = if cx.pair(keymap).is_some_and(|(first, _)| cx.keymapp(first)) {
            keymap
        } else if keymap != Value::NIL {
            let global = cx.global_map();
            let rest = cx.cons(global, Value::NIL);
            cx.cons(keymap, rest)
        } else {
            cx.current_active_maps(false, Value::NIL)?
        };
        let (definition, firstonly) = (cx.sympos_bare(definition), cx.sympos_bare(firstonly));
        Ok(Self {
            definition, firstonly, noindirect, no_remap, maps, modifier: preferred_modifier(cx)?, stage: Stage::Remap,
            pending: Value::NIL, at: 0, later: Value::NIL, remapped: false, found: Value::NIL, carried: Value::NIL,
        })
    }
    pub(crate) fn values(&self) -> Faulty<[Value; Self::VALUES]> {
        let count = |count: usize| integer(i64::try_from(count).unwrap_or(i64::MAX));
        let stage = STAGES.iter().position(|stage| *stage == self.stage).unwrap_or(0);
        Ok([self.definition, self.firstonly, Value::from_bool(self.noindirect), Value::from_bool(self.no_remap), self.maps, integer(self.modifier)?, count(stage)?,
            self.pending, count(self.at)?, self.later, Value::from_bool(self.remapped), self.found, self.carried])
    }
    pub(crate) fn from_values(values: &[Value]) -> Self {
        let count = |value: Value| value.index_value().unwrap_or(0);
        Self {
            definition: values[0], firstonly: values[1], noindirect: values[2] != Value::NIL, no_remap: values[3] != Value::NIL, maps: values[4],
            modifier: values[5].integer_value().unwrap_or(0), stage: STAGES[count(values[6]).min(STAGES.len() - 1)], pending: values[7],
            at: count(values[8]), later: values[9], remapped: values[10] != Value::NIL, found: values[11], carried: values[12],
        }
    }
    /// `[remap COMMAND]`, the key of COMMAND's remapping.
    fn remap_key(cx: &mut Leaf<'_>, command: Value) -> Value {
        let remap = cx.intern("remap");
        cx.vector(&[remap, command])
    }
    fn nomenus(&self, cx: &mut Leaf<'_>) -> bool {
        self.firstonly != Value::NIL && self.firstonly != cx.intern("non-ascii")
    }
    /// The sequences bound to DEFINITION, before shadowing.
    fn candidates(&self, cx: &mut Leaf<'_>, maps: &[Value], definition: Value) -> Faulty<Value> {
        let nomenus = self.nomenus(cx);
        candidates(cx, maps, definition, self.noindirect, nomenus)
    }

    /// Go on to the query's value, or to the next menu filter to apply.
    /// Each lookup is `shadow_lookup`: one `lookup-key` over the keymaps'
    /// list, of the key itself (the walk takes a range event's first
    /// character when it reaches it).
    pub(crate) fn advance(&mut self, cx: &mut Leaf<'_>) -> Walk<Value> {
        loop {
            cx.map_poll()?;
            let key = match self.next(cx)? {
                Next::Answer(answer) => return Ok(answer),
                Next::Lookup(key) => key,
            };
            let binding = match cx.key_walk(self.maps, key, false)? {
                (_, Walked::Done(binding)) => binding,
                (walk, Walked::Filter { filter, object }) => return Err(Stop::Filter { walk: Box::new(walk), filter, object }),
            };
            if let Some(answer) = self.looked_up(cx, binding)? { return Ok(answer); }
        }
    }
    /// The stages up to the next lookup, or the query's answer.
    fn next(&mut self, cx: &mut Leaf<'_>) -> Faulty<Next> {
        loop {
            match self.stage {
                // A remapped command's keys are those of the command it is remapped to.
                Stage::Remap if cx.kind(self.definition) == Kind::Symbol => return Ok(Next::Lookup(Self::remap_key(cx, self.definition))),
                Stage::Remap => { self.looked_up(cx, Value::NIL)?; }
                Stage::Advertised => match cx.pair(self.later) {
                    Some((key, _)) => return Ok(Next::Lookup(key)),
                    None if self.later != Value::NIL => return Ok(Next::Lookup(self.later)),
                    None => {
                        let maps = elements(cx, self.maps)?;
                        (self.pending, self.at, self.stage) = (self.candidates(cx, &maps, self.definition)?, 0, Stage::Sequence);
                    }
                },
                Stage::Sequence if self.at < cx.vector_len(self.pending)? => return Ok(Next::Lookup(self.sequence(cx)?)),
                Stage::Sequence if self.remapped => return Ok(Next::Answer(self.answer(cx)?)),
                Stage::Sequence => {
                    let later = elements(cx, self.later)?;
                    (self.pending, self.at, self.later, self.remapped) = (cx.vector_from(later), 0, Value::NIL, true);
                }
                Stage::Remapped => return Ok(Next::Lookup(Self::remap_key(cx, self.carried))),
            }
        }
    }
    /// The stage that asked for a lookup goes on with its BINDING, nil when
    /// the key is too long for the keymaps: the query's answer when that is
    /// its first key, else None.
    pub(crate) fn looked_up(&mut self, cx: &mut Leaf<'_>, binding: Value) -> Faulty<Option<Value>> {
        let binding = if binding.integer_value().is_some() { Value::NIL } else { cx.sympos_bare(binding) };
        match self.stage {
            Stage::Remap => {
                if !self.no_remap && binding != Value::NIL { self.definition = binding; }
                let advertises = self.firstonly != Value::NIL && cx.kind(self.definition) == Kind::Symbol;
                self.later = if advertises { let property = cx.intern(":advertised-binding"); cx.symbol_property(self.definition, property)? } else { Value::NIL };
                self.stage = Stage::Advertised;
                Ok(None)
            }
            // The first advertised binding that runs the definition is its key.
            Stage::Advertised => {
                let (key, rest) = cx.pair(self.later).unwrap_or((self.later, Value::NIL));
                if binding == self.definition { return Ok(Some(key)); }
                self.later = rest;
                Ok(None)
            }
            // A binding another keymap shadows does not run the definition.
            Stage::Sequence if self.remapped && binding != Value::NIL && cx.kind(binding) == Kind::Symbol => {
                (self.carried, self.stage) = (binding, Stage::Remapped);
                Ok(None)
            }
            Stage::Sequence => {
                let sequence = self.sequence(cx)?;
                self.runs(cx, sequence, binding)
            }
            Stage::Remapped => {
                let value = if binding == Value::NIL { self.carried } else { binding };
                let sequence = self.sequence(cx)?;
                (self.carried, self.stage) = (Value::NIL, Stage::Sequence);
                self.runs(cx, sequence, value)
            }
        }
    }
    /// The sequence at `at` of `pending`.
    fn sequence(&self, cx: &mut Leaf<'_>) -> Faulty<Value> {
        cx.vector_get(self.pending, integer(i64::try_from(self.at).unwrap_or(i64::MAX))?)
    }
    /// The query's value once every sequence is checked: those found, each
    /// once, or with FIRSTONLY the one it prefers.
    fn answer(&self, cx: &mut Leaf<'_>) -> Faulty<Value> {
        let (found, mut steps) = (elements(cx, self.found)?, Steps::default());
        if self.firstonly == Value::NIL {
            let mut answer = Value::NIL;
            for sequence in distinct(cx, found.into_iter().rev())?.into_iter().rev() {
                cx.map_step(&mut steps)?;
                let sequence = given(cx, sequence)?;
                answer = cx.cons(sequence, answer);
            }
            return Ok(answer);
        }
        // No sequence uses the preferred modifier: the best of the others,
        // the first found.
        let mut best = found.last().copied();
        if self.modifier != 0 {
            for &sequence in found.iter().rev() {
                cx.map_step(&mut steps)?;
                if preferred(&cx.vector_values(sequence)?, self.modifier) > 0 { best = Some(sequence); break; }
            }
        }
        best.map_or(Ok(Value::NIL), |sequence| given(cx, sequence))
    }
    /// SEQUENCE, the one at `at`, runs VALUE: note it when that is the
    /// definition, and give it when it is the first key asked for.
    fn runs(&mut self, cx: &mut Leaf<'_>, mut sequence: Value, value: Value) -> Faulty<Option<Value>> {
        self.at += 1;
        if !equal(cx, value, self.definition)? { return Ok(None); }
        let mut events = cx.vector_values(sequence)?;
        // The keys of a command remapped to the definition come later.
        if let ([first, command], false, false) = (&events[..], self.no_remap, self.remapped)
            && *first == cx.intern("remap")
            && cx.kind(*command) == Kind::Symbol
        {
            let maps = elements(cx, self.maps)?;
            let sequences = self.candidates(cx, &maps, *command)?;
            let mut steps = Steps::default();
            for sequence in cx.vector_values(sequences)?.into_iter().rev() {
                cx.map_step(&mut steps)?;
                self.later = cx.cons(sequence, self.later);
            }
            return Ok(None);
        }
        // One entry stands for a menu's strings.
        if events.last().is_some_and(|&last| cx.is_string(last)) {
            *events.last_mut().expect("an event") = cx.string("(any string)");
            sequence = cx.vector(&events);
        }
        let non_key = cx.intern("non-key-event");
        let ignored = matches!(events[..], [event] if cx.kind(event) == Kind::Symbol && cx.symbol_property(event, non_key)? != Value::NIL);
        if !ignored { self.found = cx.cons(sequence, self.found); }
        let first = self.firstonly == cx.intern("non-ascii") || self.firstonly != Value::NIL && preferred(&events, self.modifier) == 2;
        if first { given(cx, sequence).map(Some) } else { Ok(None) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Vm;
    use crate::quit::query_polls::{count, press};

    fn vm() -> Vm {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.enter_busy();
        vm
    }
    /// The events of the first key of DEFINITION in MAPS, none when it has
    /// none, or None for a quit.
    fn first_key(vm: &mut Vm, definition: Value, maps: Value) -> Option<Vec<Value>> {
        let quit = vm.intern("quit");
        let mut cx = Leaf::new(vm);
        match Query::new(&mut cx, definition, maps, Value::TRUE, false, false).map_err(Stop::from).and_then(|mut query| query.advance(&mut cx)) {
            Ok(key) => Some(cx.vector_values(key).unwrap_or_default()),
            Err(Stop::Fault(Fault::Signal(condition, _))) if condition == quit => None,
            _ => panic!("neither a key nor a quit"),
        }
    }

    /// C-g ends the first lookup in a large keymap at the poll it comes
    /// before, whichever that is, and a lookup that quit while it made an
    /// index keeps none of it: the next walks the keymap and finds the key.
    #[test]
    fn a_press_ends_a_cold_lookup_at_any_poll() {
        let mut vm = vm();
        let (signal, command) = (vm.quit_signal(), vm.intern("c"));
        let maps = vm.eval_source_raw("(let ((map (list (make-vector 3000 'c))) (i 0)) (while (< i 3000) (setq map (cons (cons (+ i 4000) i) map) i (1+ i))) (list (cons 'keymap map)))").unwrap();
        assert!(signal.interrupt(), "a busy evaluator takes the press");
        assert_eq!(first_key(&mut vm, command, maps), None, "a press that came before");
        let key = Some(vec![Value::expect_fixnum(0)]);
        let [cold, warm] = [(); 2].map(|()| {
            let (found, polls) = count(None, || first_key(&mut vm, command, maps));
            assert_eq!(found, key);
            polls
        });
        assert!(cold > warm + 12, "{cold} polls in a cold lookup, {warm} in a warm one");
        for at in 1..=cold {
            // A store into the keymap makes the next lookup a cold one.
            let cx = &mut Leaf::new(&mut vm);
            let entry = cx.pair(maps).and_then(|(map, _)| cx.pair(map)).and_then(|(_, rest)| cx.pair(rest)).expect("an entry").0;
            cx.setcdr(entry, Value::expect_fixnum(at)).ok().expect("a store");
            let (found, polls) = press(&signal, at, || first_key(&mut vm, command, maps));
            assert_eq!((found, polls), (None, at), "pressed at poll {at} of {cold}");
            let walks = vm.where_is_walks();
            assert_eq!(first_key(&mut vm, command, maps), key, "after a quit at poll {at}");
            assert!(vm.where_is_walks() == walks + 1 || at > cold - warm, "a quit at poll {at} of {cold} left an index");
        }
    }

    /// Nor do keymaps with no binding hold it off, which the walk meets a
    /// billion times over here and gives nothing for, nor the autoloaded
    /// parents it declines to load.
    #[test]
    fn a_press_ends_a_walk_that_finds_no_binding() {
        let mut vm = vm();
        let signal = vm.quit_signal();
        vm.eval_source_raw("(fset 'auto (list 'autoload \"no-such-file\" nil nil 'keymap))").unwrap();
        for leaf in ["(list 'keymap)", "(cons 'keymap 'auto)"] {
            let parts = vm.eval_source_raw(&format!("(let ((shared (lambda (levels) (let ((map {leaf})) (while (> levels 0) (setq map (list 'keymap map map) levels (1- levels))) (list map)))))
                                                       (vector 1.5 (funcall shared 14) (funcall shared 30)))")).unwrap();
            let [definition, small, large] = Leaf::new(&mut vm).vector_values(parts).ok().expect("a vector")[..] else { panic!("three parts") };
            let (found, polls) = count(None, || first_key(&mut vm, definition, small));
            assert_eq!(found, Some(Vec::new()), "{leaf}");
            assert!(polls > 30, "{polls} polls while 32,768 keymaps are met, {leaf} last");
            assert_eq!(press(&signal, 30, || first_key(&mut vm, definition, large)), (None, 30), "{leaf}");
        }
    }

    /// Nor do the symbols of a large index, looked over again when a function
    /// was written: an unrelated one's, or one of theirs. The index stands.
    #[test]
    fn a_press_ends_the_check_of_an_index() {
        let mut vm = vm();
        let signal = vm.quit_signal();
        let parts = vm.eval_source_raw("(let ((map nil) (i 0)) (while (< i 5000) (setq map (cons (cons i (make-symbol \"c\")) map) i (1+ i)))
                                          (vector (cdr (car map)) (list (cons 'keymap map)) (make-symbol \"other\") (symbol-function 'car)))").unwrap();
        let [command, maps, other, function] = Leaf::new(&mut vm).vector_values(parts).ok().expect("a vector")[..] else { panic!("four parts") };
        let key = Some(vec![Value::expect_fixnum(4999)]);
        assert_eq!(first_key(&mut vm, command, maps), key);
        let (_, warm) = count(None, || first_key(&mut vm, command, maps));
        let walks = vm.where_is_walks();
        for (written, scans) in [(other, 1), (command, 2)] {
            let write = |vm: &mut Vm| { Leaf::new(vm).set_symbol_function(written, function).ok().expect("a function"); };
            write(&mut vm);
            let (found, polls) = count(None, || first_key(&mut vm, command, maps));
            assert_eq!((found, polls), (key.clone(), warm + 5 * scans), "{scans} scans of 5,000 symbols");
            for at in 1..=polls {
                write(&mut vm);
                assert_eq!(press(&signal, at, || first_key(&mut vm, command, maps)), (None, at));
                assert_eq!(first_key(&mut vm, command, maps), key, "after a quit at poll {at}");
            }
        }
        assert_eq!(vm.where_is_walks(), walks);
    }

    /// Nor does a command with many keys hold C-g off while each is compared.
    #[test]
    fn a_press_ends_the_compare_of_the_keys_found() {
        let mut vm = vm();
        let signal = vm.quit_signal();
        let keys = vm.eval_source_raw("(make-vector 3000 [?a])").unwrap();
        let mut cx = Leaf::new(&mut vm);
        let keys = cx.vector_values(keys).ok().expect("keys");
        assert_eq!(distinct(&mut cx, keys.clone()).ok().map(|kept| kept.len()), Some(1));
        assert!(signal.interrupt(), "a busy evaluator takes the press");
        assert!(matches!(distinct(&mut cx, keys), Err(Fault::Signal(..))));
    }
}
