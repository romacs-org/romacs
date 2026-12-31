//! Register VM intermediate representation (`Op`, `Function`, `Builder`),
//! lambda-list validation, IR dump, capture pruning, and peephole optimizer.
use crate::{
    CaptureLayout, Form, GeneratedName, LocalSpecials, NameMap, NameSet, Result, Value, Vm,
    macro_record,
};
use std::sync::Arc;

#[derive(Clone, Copy, Debug, romacs_snapshot::Snapshot)]
pub(crate) enum Op {
    Const(usize, Value),
    Move(usize, usize),
    Cell(usize),
    ReadCell(usize, usize),
    WriteCell(usize, usize),
    Global(usize, usize),
    SetGlobal(usize, usize),
    Bind(usize, usize),
    Unbind(usize),
    /// A `let` binding `eval` compiled before its symbol was special
    /// (VM2-LATE-SPECIAL1): (slot, cell).  Bound dynamically when the
    /// symbol is special as the binding is made, its cell then holding
    /// `Value::UNBOUND`, which the late reads and writes forward to the
    /// symbol's dynamic value; else the cell keeps the lexical value.
    BindLate(usize, usize),
    /// Ends a late binding: unbinds it when it was made dynamically. (cell)
    UnbindLate(usize),
    /// (destination, cell, slot): a late binding's value.
    ReadLate(usize, usize, usize),
    /// (cell, source, slot): sets a late binding.
    WriteLate(usize, usize, usize),
    /// (destination, cell): t when the late binding was made dynamically.
    LateForwarded(usize, usize),
    Jump(usize),
    Unless(usize, usize),
    Closure(usize, usize, usize),
    Define(usize, usize),
    DefineMacro(usize, usize),
    Call(usize, usize, usize, usize),
    Direct(usize, usize, usize, usize),
    /// A call GNU compiles to a byte code (sealed.rs): the primitive itself,
    /// never the function cell. (destination, symbol slot, first argument, count)
    Sealed(usize, usize, usize, usize),
    /// `romacs--map-list`'s turn: while the count at START+2 is a positive
    /// fixnum and the tail at START+1 a cons, call the function at FUNCTION
    /// with the tail's car, put at START, as `Call(dest, function, start, 1)`;
    /// else go to DONE. (destination, function, start, done)
    MapCall(usize, usize, usize, usize),
    /// `romacs--map-list`'s back edge: the tail at START+1 to its cdr, the
    /// count at START+2 one less, then a jump to LOOP. (start, loop)
    MapNext(usize, usize),
    Return(usize),
    Catch(usize, usize, usize),
    Condition(usize, Value, usize),
    PopHandlers(usize),
    Protect(usize, usize, usize),
    LeaveProtect(usize),
    ResumeExit,
}

impl Op {
    // Register operands only: slots, function ids, branch targets, and arities
    // are different coordinate spaces. Argument windows stay contiguous because
    // capture pruning removes only unused registers from the frame prefix.
    /// Every register operand, read where `map_registers` would rewrite: a
    /// call's argument window aside, which `window` gives whole.
    pub(crate) fn each_register(&self, visit: &mut impl FnMut(usize)) {
        match *self {
            Self::Const(d, _) | Self::Global(d, _) | Self::Closure(d, _, _) | Self::Condition(d, _, _)
            | Self::Protect(d, _, _) | Self::Direct(d, ..) | Self::Sealed(d, ..) => visit(d),
            Self::Move(d, s) | Self::ReadCell(d, s) | Self::WriteCell(d, s) | Self::ReadLate(d, s, _)
            | Self::WriteLate(d, s, _) | Self::LateForwarded(d, s) | Self::Call(d, s, _, _) | Self::MapCall(d, s, _, _)
            | Self::Catch(d, s, _) => {
                visit(d);
                visit(s);
            }
            Self::BindLate(_, r) | Self::UnbindLate(r) | Self::Cell(r) | Self::SetGlobal(_, r) | Self::Bind(_, r)
            | Self::Define(_, r) | Self::DefineMacro(_, r) | Self::Return(r) | Self::LeaveProtect(r)
            | Self::Unless(r, _) => visit(r),
            Self::Unbind(_) | Self::Jump(_) | Self::MapNext(..) | Self::PopHandlers(_) | Self::ResumeExit => {}
        }
    }
    /// A call's argument window: its first register and its count.
    pub(crate) fn window(&self) -> Option<(usize, usize)> {
        match *self {
            Self::Call(_, _, start, count) | Self::Direct(_, _, start, count) | Self::Sealed(_, _, start, count) => {
                Some((start, count))
            }
            // The argument, the tail and the count.
            Self::MapCall(_, _, start, _) | Self::MapNext(start, _) => Some((start, 3)),
            _ => None,
        }
    }
    pub(crate) fn map_registers(&mut self, map: &mut impl FnMut(usize) -> usize) {
        match self {
            Self::Const(r, _) | Self::Global(r, _) | Self::Closure(r, _, _) | Self::Condition(r, _, _)
            | Self::Protect(r, _, _) | Self::BindLate(_, r) | Self::UnbindLate(r) | Self::Cell(r)
            | Self::SetGlobal(_, r) | Self::Bind(_, r) | Self::Define(_, r) | Self::DefineMacro(_, r)
            | Self::Return(r) | Self::LeaveProtect(r) | Self::Unless(r, _) | Self::MapNext(r, _) => *r = map(*r),
            Self::Move(dst, src) | Self::ReadCell(dst, src) | Self::WriteCell(dst, src)
            | Self::ReadLate(dst, src, _) | Self::WriteLate(dst, src, _) | Self::LateForwarded(dst, src)
            | Self::Direct(dst, _, src, _) | Self::Sealed(dst, _, src, _) | Self::Catch(dst, src, _) => {
                *dst = map(*dst);
                *src = map(*src);
            }
            Self::Call(dst, target, start, _) | Self::MapCall(dst, target, start, _) => {
                *dst = map(*dst);
                *target = map(*target);
                *start = map(*start);
            }
            Self::Unbind(_) | Self::Jump(_) | Self::PopHandlers(_) | Self::ResumeExit => {}
        }
    }
    pub(crate) fn visit_values(&mut self, visit: &mut impl FnMut(&mut Value)) {
        match self {
            Self::Const(_, v) | Self::Condition(_, v, _) => visit(v),
            _ => {}
        }
    }
}

#[derive(Clone, Debug, Default, romacs_snapshot::Snapshot)]
pub(crate) struct Function {
    // Compiler-only derived metadata for newly compiled closure trees.
    pub(crate) capture_mutations: Vec<bool>,
    pub(crate) code: Vec<Op>,
    pub(crate) regs: usize,
    pub(crate) captures: usize,
    pub(crate) arity: usize,
    pub(crate) required: usize,
    pub(crate) rest: bool,
    pub(crate) sites: Vec<Vec<usize>>,
    /// R215: a body held UNEXPANDED until its first call, as GNU's evaluator
    /// holds an interpreted closure's body before macroexp.el is loaded.
    /// `code` is empty while this is present; every frame entry forces it.
    pub(crate) lazy: Option<Arc<LazyBody>>,
    /// Source retained while this version has live dependencies. Like
    /// `lazy`, this is private at a collection point. Only one can be set.
    pub(crate) source: Option<Arc<LazyBody>>,
    /// Cells that affect compilation without being direct macro uses
    /// (unresolved heads and the expander's own dependencies).
    pub(crate) late: Box<[macro_record::Dependency]>,
    /// Stable closure ids point directly at their latest replacement.
    /// Frames retain the immutable code id selected when they entered.
    pub(crate) current: Option<usize>,
    /// The binding dialect for interpreting an empty capture environment.
    pub(crate) dynamic: Option<bool>,
    /// Slot 2 metadata in capture-register order, with the local special
    /// declarations. Code images do not record this layout.
    pub(crate) environment: Option<CaptureLayout>,
    /// A compiled-Lisp body not yet decoded (`compiled_lisp`), decoded at
    /// its first call (`decode_pending`). `code` is empty while it is here.
    pub(crate) pending: Option<Box<PendingBody>>,
    /// The lambda list as written, GNU's interpreted-closure slot 0
    /// (`(aref CLOSURE 0)', which `help-function-arglist' reads). Code
    /// images and source-cache entries holding a generated symbol do not
    /// record it.
    pub(crate) params: Option<Vec<Form>>,
    /// Its structural key (`closure_key`): closures of two lambdas with the
    /// same key and `equal` captures are `equal`, as GNU's are. None where
    /// the source has no canonical spelling; such closures compare by
    /// identity.
    pub(crate) key: Option<u128>,
    /// The function cells its compile expanded through, sorted
    /// (`macro_record`): empty for code no compile here made (images,
    /// compiled Lisp) and for a lazy body until it is forced.
    pub(crate) macros: Box<[macro_record::MacroUse]>,
    /// Loaded from a compiled-Lisp artifact, as GNU loads a `.elc` file:
    /// its closures are compiled functions to `type-of` and the predicates
    /// (ledger/divergences VM2-BYTECODE1). What a session compiles from
    /// source is GNU's interpreted function.
    pub(crate) artifact: bool,
}

impl Function {
    /// An independent lazy body with this closure's calling convention.
    pub(super) fn unexpanded(&self, source: &LazyBody) -> Self {
        Self {
            lazy: Some(Arc::new(source.clone())), source: None, current: None,
            code: Vec::new(), sites: Vec::new(), regs: 0, pending: None,
            macros: Box::default(), late: Box::default(), artifact: false,
            captures: self.captures, capture_mutations: self.capture_mutations.clone(),
            arity: self.arity, required: self.required, rest: self.rest,
            params: self.params.clone(), key: self.key, dynamic: self.dynamic,
            environment: self.environment.clone(),
        }
    }
}

/// A function body a compiled load left in its artifact's bytes
/// (`Functions::decode_pending`), with what the body names: a collection keeps
/// its VALUES (moving them with the heap) and CHILDREN alive, as it would
/// through decoded code.
#[derive(Clone, Debug, romacs_snapshot::Snapshot)]
pub(crate) struct PendingBody {
    pub(crate) bytes: Arc<Vec<u8>>,
    pub(crate) body: std::ops::Range<usize>,
    pub(crate) values: Vec<Value>,
    pub(crate) children: Vec<usize>,
    /// The artifact's names, as slots.
    pub(crate) names: Arc<Vec<usize>>,
}

/// A lambda expands at its first call. A form deferred to its reach
/// compiles its root strictly, in loader order. Only a deferred file
/// form may declare specials for the rest of the file.
#[derive(Clone, Copy, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub(crate) enum LazyOrigin {
    Lambda,
    Deferred,
    FileForm,
}

impl LazyOrigin {
    pub(crate) fn deferred(self) -> bool {
        self != Self::Lambda
    }

    pub(crate) fn file_level(self) -> bool {
        self == Self::FileForm
    }
}

/// The unexpanded body of a function defined in GNU's non-eager load regime
/// (src/lread.c:2183: `internal-macroexpand-for-load` not yet fbound).
///
/// `body` is ordinary heap Lisp data: the collector marks it through the
/// owning function's code mark and forwards it with every other code Value
/// (gc.rs). Only functions with live dependencies retain it after compilation.
/// Everything else is compiler-owned Rust data and needs no tracing. The
/// captured lexical environment is NOT here: it is the closure's ordinary
/// capture vector, one register per visible lexical binding in `names` order.
#[derive(Clone, Debug, romacs_snapshot::Snapshot)]
pub(crate) struct LazyBody {
    /// Original initial-obarray slots for arguments then captures. These
    /// slots stay allocated after unintern, unlike a spelling's new owner.
    pub(crate) binders: Box<[usize]>,
    pub(crate) body: Value,
    pub(crate) args: Vec<Form>,
    pub(crate) names: Vec<Name>,
    pub(crate) cells: Vec<bool>,
    /// Which of the captures are late bindings (`Binding::late`), and the
    /// binding each hides (`Binding::shadow`).
    pub(crate) lates: Vec<bool>,
    pub(crate) shadows: Vec<Option<GeneratedName>>,
    pub(crate) local_specials: LocalSpecials,
    pub(crate) pending_specials: NameSet<String>,
    pub(crate) dynamic_scope: bool,
    pub(crate) origin: LazyOrigin,
    /// Compiled for `eval` (`evaluating`): its quoted objects are the very
    /// structure `eval` was handed, as GNU's interpreter evaluates it.
    pub(crate) evaluated: bool,
    /// Made while interpreting a source file (`Regime::interpreting`).
    pub(crate) interpreting: bool,
}

impl LazyBody {
    /// The lexical environment the body compiles in: one binding per
    /// capture register, as the closure was made.
    pub(crate) fn outer(&self) -> NameMap<Name, Binding> {
        self.names
            .iter()
            .zip(&self.cells)
            .enumerate()
            .zip(self.lates.iter().zip(&self.shadows))
            .map(|((reg, (name, &cell)), (&late, &shadow))| (name.clone(), Binding { reg, cell, late, shadow }))
            .collect()
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Binding {
    pub(crate) reg: usize,
    pub(crate) cell: bool,
    /// A late binding: its cell is read and written through the late ops
    /// (`Op::BindLate`).
    pub(crate) late: bool,
    /// A late binding's view of the lexical binding of its name it hides,
    /// kept in the environment under this compiler name: while the late
    /// binding is dynamic, GNU's lexical lookups still find that one.
    pub(crate) shadow: Option<GeneratedName>,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, romacs_snapshot::Snapshot)]
pub(crate) enum Name {
    Source(String),
    Generated(GeneratedName),
}

impl Name {
    pub(crate) fn check_parameter(&self) -> Result<()> {
        if matches!(self.source(), Some("nil" | "t")) {
            return Err("cannot bind a constant".into());
        }
        Ok(())
    }

    pub(crate) fn source(&self) -> Option<&str> {
        match self {
            Self::Source(s) => Some(s),
            Self::Generated(_) => None,
        }
    }
}

/// What the compilation of one function is asked for beside its source. A
/// function nested in it is asked for its own.
#[derive(Clone, Copy, Default)]
pub(crate) struct FunctionRequest<'a> {
    /// Keep every capture register, used or not.
    pub(crate) keep_captures: bool,
    /// The closure slots `closure` takes out of the body (an interactive
    /// spec and its modes), which its structural key covers as GNU's `equal`
    /// compares them (`closure_key`).
    pub(crate) key_extra: &'a [Form],
    /// `Builder::loader_order`.
    pub(crate) loader_order: bool,
    /// `Builder::file_level`.
    pub(crate) file_level: bool,
    /// The first form is a deferred call reached (`Vm::expr_reached`).
    pub(crate) reached: bool,
}

/// Checkpoint of `Builder`'s lexical environment and local-special undo trails.
#[derive(Clone, Copy)]
pub(crate) struct ScopeMark { env: usize, specials: usize }

pub(crate) struct Builder {
    pub(crate) code: Vec<Op>,
    pub(crate) next: usize,
    env: NameMap<Name, Binding>,
    env_trail: Vec<(Name, Option<Binding>)>,
    pub(crate) sites: Vec<Vec<usize>>,
    local_specials: LocalSpecials,
    specials_trail: Vec<String>,
    /// GNU's loader order for an unbound head (its loader is its
    /// interpreter): a top-level request (`compile`) or a form deferred to
    /// its reach, never a lambda body nested in one.
    pub(crate) loader_order: bool,
    /// A loading file's form itself (`compile` seeded with the file's
    /// specials), whose value-less defvars declare for the file's rest.
    pub(crate) file_level: bool,
    /// The head of the deferred call being reached, while it compiles: with
    /// no function, that call compiles to signal void-function at once, not
    /// to defer again. Consumed by the call's own compilation.
    pub(crate) reached_head: Option<usize>,
}

impl Builder {
    pub(crate) fn new(local_specials: LocalSpecials, loader_order: bool, file_level: bool) -> Self {
        Self {
            code: Vec::new(), next: 0, env: NameMap::default(), env_trail: Vec::new(),
            sites: Vec::new(), local_specials, specials_trail: Vec::new(),
            loader_order, file_level, reached_head: None,
        }
    }

    pub(crate) fn env(&self) -> &NameMap<Name, Binding> { &self.env }
    pub(crate) fn local_specials(&self) -> &LocalSpecials { &self.local_specials }

    pub(crate) fn env_insert(&mut self, name: Name, binding: Binding) {
        let prev = self.env.insert(name.clone(), binding);
        self.env_trail.push((name, prev));
    }

    pub(crate) fn env_remove(&mut self, name: &Name) {
        if let Some(prev) = self.env.remove(name) { self.env_trail.push((name.clone(), Some(prev))); }
    }

    pub(crate) fn declare_local_special(&mut self, name: String) {
        if !self.local_specials.contains(&name) {
            self.specials_trail.push(name.clone());
            self.local_specials.insert(name);
        }
    }

    pub(crate) fn scope_mark(&self) -> ScopeMark {
        ScopeMark { env: self.env_trail.len(), specials: self.specials_trail.len() }
    }

    pub(crate) fn restore_env(&mut self, mark: ScopeMark) {
        if self.env_trail.len() > mark.env {
            for (name, prev) in self.env_trail.drain(mark.env..).rev() {
                match prev {
                    Some(binding) => { self.env.insert(name, binding); }
                    None => { self.env.remove(&name); }
                }
            }
        }
    }

    pub(crate) fn restore_scope(&mut self, mark: ScopeMark) {
        self.restore_env(mark);
        if self.specials_trail.len() > mark.specials {
            for name in self.specials_trail.drain(mark.specials..).rev() {
                self.local_specials.remove(&name);
            }
        }
    }

    pub(crate) fn constant(&mut self, value: Value) -> usize {
        let reg = self.reg();
        self.emit(Op::Const(reg, value));
        reg
    }

    pub(crate) fn copy_register(&mut self, source: usize) -> usize {
        let dest = self.reg();
        self.emit(Op::Move(dest, source));
        dest
    }

    /// Capture the registers in the function's ABI order and emit its closure.
    pub(crate) fn emit_closure(&mut self, id: usize, names: &[Name]) -> usize {
        let site = self.sites.len();
        self.sites.push(names.iter().map(|name| self.env[name].reg).collect());
        let result = self.reg();
        self.emit(Op::Closure(result, id, site));
        result
    }

    pub(crate) fn reg(&mut self) -> usize {
        let r = self.next;
        self.next += 1;
        r
    }
    pub(crate) fn emit(&mut self, op: Op) -> usize {
        let i = self.code.len();
        self.code.push(op);
        i
    }
}

/// Validate a lambda list as `Vm::function` does and return
/// (positional parameters, required parameters, &rest present).
pub(crate) fn lambda_arity(args: &[Form]) -> Result<(usize, usize, bool)> {
    lambda_parameters(args, |name| name.check_parameter())
}

/// Visit each parameter in binding order. Lazy arity checks reject constants
/// immediately, while eager compilation binds after parsing the whole list.
pub(crate) fn lambda_parameters(
    args: &[Form], mut visit: impl FnMut(Name) -> Result<()>,
) -> Result<(usize, usize, bool)> {
    let mut positional = 0;
    let mut required = 0;
    let mut optional = false;
    let mut rest = false;
    for (i, arg) in args.iter().enumerate() {
        let name = arg.name()?;
        if name.source() == Some("&optional") && !optional && !rest {
            optional = true;
            continue;
        }
        if name.source() == Some("&rest") && !rest && i + 2 == args.len() {
            rest = true;
            continue;
        }
        // GNU binds a repeated name again; the last binding wins. Any other
        // `&' name is an ordinary parameter to it (funcall_lambda).
        if matches!(name.source(), Some("&optional" | "&rest")) {
            return Err("invalid lambda argument list".into());
        }
        visit(name)?;
        if !optional && !rest {
            required += 1;
        }
        positional += 1;
    }
    if rest && positional == 0 {
        return Err("missing rest parameter".into());
    }
    Ok((positional - usize::from(rest), required, rest))
}

impl Vm {
    /// Read compiled data only: never enters Lisp, executes code, or warms caches.
    ///
    /// # Errors
    ///
    /// Returns an error if the entry is no longer live, a pending body
    /// cannot be decoded, or a Lisp operand cannot be displayed.
    pub fn dump_ir(&self, entry: usize) -> Result<String> {
        use std::fmt::Write;
        self.request_code.require_live(entry)?;
        let mut out = format!("entry f{entry}\n");
        let mut symbols: Vec<usize> = self.names.slots().chain(self.names.private_slots()).collect();
        symbols.sort_unstable();
        for slot in symbols {
            let _ = writeln!(&mut out, "symbol s{slot} = {}", self.symbol_names[slot]);
        }
        for (id, f) in self.functions.iter().enumerate() {
            let decoded;
            let f = if f.pending.is_some() {
                decoded = self.functions.decode_pending(f, self.slots.len())?;
                &decoded
            } else {
                f
            };
            let _ = writeln!(
                &mut out,
                "fn f{id} args={} required={} rest={} captures={} registers={}",
                f.arity, f.required, f.rest, f.captures, f.regs
            );
            for (pc, &op) in f.code.iter().enumerate() {
                let line = op.format(&f.sites, |value| self.display(value))?;
                let _ = writeln!(&mut out, "  {pc:04} {line}");
            }
        }
        Ok(out)
    }
}

impl Op {
    fn format(self, sites: &[Vec<usize>], display: impl FnOnce(Value) -> Result<String>) -> Result<String> {
        Ok(match self {
            Self::Const(d, v) => format!("r{d} = const {}", display(v)?),
            Self::Move(d, s) => format!("r{d} = r{s}"),
            Self::Cell(r) => format!("r{r} = new-cell r{r}"),
            Self::ReadCell(d, s) => format!("r{d} = cell-value r{s}"),
            Self::WriteCell(d, s) => format!("cell-value r{d} = r{s}"),
            Self::Global(d, s) => format!("r{d} = value s{s}"),
            Self::Sealed(d, s, start, count) => format!("r{d} = sealed s{s} r{start}..+{count}"),
            Self::SetGlobal(s, r) => format!("value s{s} = r{r}"),
            Self::Bind(s, r) => format!("bind-special s{s} r{r}"),
            Self::Unbind(n) => format!("unbind {n}"),
            Self::BindLate(s, r) => format!("bind-late s{s} cell r{r}"),
            Self::UnbindLate(r) => format!("unbind-late cell r{r}"),
            Self::ReadLate(d, c, s) => format!("r{d} = late-value cell r{c} s{s}"),
            Self::WriteLate(c, v, s) => format!("late-value cell r{c} s{s} = r{v}"),
            Self::LateForwarded(d, c) => format!("r{d} = late-dynamic cell r{c}"),
            Self::Jump(to) => format!("jump {to:04}"),
            Self::Unless(r, to) => format!("unless r{r} jump {to:04}"),
            Self::Closure(d, target, site) => format!("r{d} = closure f{target} captures {:?}", sites[site]),
            Self::Define(s, r) => format!("function s{s} = r{r}"),
            Self::DefineMacro(s, r) => format!("macro s{s} = r{r}"),
            Self::Call(d, t, start, n) => format!("r{d} = funcall r{t} args r{start} count {n}"),
            Self::Direct(d, s, start, n) => format!("r{d} = call s{s} args r{start} count {n}"),
            Self::MapCall(d, t, start, done) => format!("r{d} = map-call r{t} cursor r{start} done {done:04}"),
            Self::MapNext(start, to) => format!("map-next cursor r{start} jump {to:04}"),
            Self::Return(r) => format!("return r{r}"),
            Self::Catch(d, tag, to) => format!("catch r{tag} -> r{d} resume {to:04}"),
            Self::Condition(d, conditions, to) => format!("condition {} -> r{d} resume {to:04}", display(conditions)?),
            Self::PopHandlers(n) => format!("pop-handlers {n}"),
            Self::Protect(d, cleanup, end) => format!("protect r{d} cleanup {cleanup:04} resume {end:04}"),
            Self::LeaveProtect(r) => format!("leave-protect r{r}"),
            Self::ResumeExit => "resume-exit".into(),
        })
    }
}

struct OpUses {
    reads: Vec<usize>,
    writes: Vec<usize>,
    targets: Vec<bool>,
}

impl OpUses {
    fn new(regs: usize, len: usize) -> Self {
        Self { reads: vec![0; regs], writes: vec![0; regs], targets: vec![false; len + 1] }
    }

    fn count(&mut self, code: &[Op], sites: &[Vec<usize>]) {
        self.reads.fill(0);
        self.writes.fill(0);
        self.targets.truncate(code.len() + 1);
        self.targets.fill(false);
        for &op in code {
            match op {
                Op::Const(d, _) | Op::Global(d, _) => self.writes[d] += 1,
                Op::Move(d, s) | Op::ReadCell(d, s) | Op::ReadLate(d, s, _) | Op::LateForwarded(d, s) => {
                    self.reads[s] += 1;
                    self.writes[d] += 1;
                }
                Op::Cell(r) => { self.reads[r] += 1; self.writes[r] += 1; }
                Op::WriteCell(d, s) | Op::WriteLate(d, s, _) => { self.reads[d] += 1; self.reads[s] += 1; }
                Op::BindLate(_, r) | Op::UnbindLate(r) | Op::SetGlobal(_, r) | Op::Bind(_, r)
                | Op::Define(_, r) | Op::DefineMacro(_, r) | Op::Return(r) | Op::LeaveProtect(r) => self.reads[r] += 1,
                Op::Unless(r, target) => { self.reads[r] += 1; self.targets[target] = true; }
                Op::Jump(target) => self.targets[target] = true,
                Op::Closure(d, _, site) => {
                    for &r in &sites[site] { self.reads[r] += 1; }
                    self.writes[d] += 1;
                }
                Op::Call(d, t, start, n) => {
                    self.reads[t] += 1;
                    for r in start..start + n { self.reads[r] += 1; }
                    self.writes[d] += 1;
                }
                // The cursor's three registers are read and written in turn.
                Op::MapCall(d, t, start, done) => {
                    self.reads[t] += 1;
                    for r in start..start + 3 { self.reads[r] += 1; self.writes[r] += 1; }
                    self.writes[d] += 1;
                    self.targets[done] = true;
                }
                Op::MapNext(start, to) => {
                    for r in start..start + 3 { self.reads[r] += 1; self.writes[r] += 1; }
                    self.targets[to] = true;
                }
                Op::Direct(d, _, start, n) | Op::Sealed(d, _, start, n) => {
                    for r in start..start + n { self.reads[r] += 1; }
                    self.writes[d] += 1;
                }
                Op::Catch(d, tag, target) => { self.writes[d] += 1; self.reads[tag] += 1; self.targets[target] = true; }
                Op::Condition(d, _, target) => { self.writes[d] += 1; self.targets[target] = true; }
                Op::Protect(d, cleanup, end) => { self.writes[d] += 1; self.targets[cleanup] = true; self.targets[end] = true; }
                Op::Unbind(_) | Op::PopHandlers(_) | Op::ResumeExit => {}
            }
        }
    }
}

/// Remove dead pure stores and self-moves in reverse so chained dead moves
/// collapse in one linear sweep without touching side-effecting ops.
fn eliminate_dead_reverse(code: &[Op], uses: &mut OpUses, dead: &mut [bool]) -> bool {
    let mut changed = false;
    for (i, &op) in code.iter().enumerate().rev() {
        match op {
            Op::Const(d, _) if uses.reads[d] == 0 => {
                dead[i] = true;
                uses.writes[d] -= 1;
                changed = true;
            }
            Op::Move(d, s) if d == s || uses.reads[d] == 0 => {
                dead[i] = true;
                uses.reads[s] -= 1;
                uses.writes[d] -= 1;
                changed = true;
            }
            _ => {}
        }
    }
    changed
}

fn retarget_op(op: Op, from: usize, to: usize) -> Option<Op> {
    match op {
        Op::Const(out, v) if out == from => Some(Op::Const(to, v)),
        Op::Move(out, r) if out == from => Some(Op::Move(to, r)),
        Op::ReadCell(out, r) if out == from => Some(Op::ReadCell(to, r)),
        Op::Global(out, slot) if out == from => Some(Op::Global(to, slot)),
        Op::Closure(out, f, site) if out == from => Some(Op::Closure(to, f, site)),
        Op::Call(out, t, a, n) if out == from => Some(Op::Call(to, t, a, n)),
        Op::MapCall(out, t, a, done) if out == from => Some(Op::MapCall(to, t, a, done)),
        Op::Direct(out, slot, a, n) if out == from => Some(Op::Direct(to, slot, a, n)),
        Op::Sealed(out, slot, a, n) if out == from => Some(Op::Sealed(to, slot, a, n)),
        _ => None,
    }
}

fn forward_moves(code: &mut [Op], uses: &mut OpUses, dead: &mut [bool]) -> bool {
    let mut changed = false;
    let mut prev_live: Option<usize> = None;
    for i in 0..code.len() {
        // A jump landing on a dead op still separates what precedes and follows it.
        if uses.targets[i] { prev_live = None; }
        if dead[i] { continue; }
        if let Op::Move(d, s) = code[i]
            && let Some(prev) = prev_live
            && uses.reads[s] == 1 && uses.writes[s] == 1 && d != s
            && let Some(replacement) = retarget_op(code[prev], s, d)
        {
            code[prev] = replacement;
            dead[i] = true;
            uses.reads[s] -= 1;
            uses.writes[s] -= 1;
            changed = true;
            continue;
        }
        prev_live = Some(i);
    }
    changed
}

fn compact_ops(code: &mut Vec<Op>, dead: &[bool], remap: &mut Vec<usize>) {
    remap.clear();
    remap.reserve(code.len() + 1);
    let mut next = 0;
    for (i, &is_dead) in dead.iter().enumerate() {
        remap.push(next);
        if !is_dead {
            if next != i { code[next] = code[i]; }
            next += 1;
        }
    }
    remap.push(next);
    code.truncate(next);
    for op in code.iter_mut() {
        match op {
            Op::Jump(t) | Op::Unless(_, t) | Op::MapCall(_, _, _, t) | Op::MapNext(_, t)
            | Op::Catch(_, _, t) | Op::Condition(_, _, t) => *t = remap[*t],
            Op::Protect(_, cleanup, end) => { *cleanup = remap[*cleanup]; *end = remap[*end]; }
            _ => {}
        }
    }
}

fn optimize_passes(mut code: Vec<Op>, sites: &[Vec<usize>], regs: usize) -> (Vec<Op>, usize) {
    if code.is_empty() { return (code, 0); }
    let mut uses = OpUses::new(regs, code.len());
    let mut dead = vec![false; code.len()];
    let mut remap = Vec::new();
    let mut passes = 0;
    loop {
        passes += 1;
        uses.count(&code, sites);
        dead.truncate(code.len());
        dead.fill(false);
        let removed = eliminate_dead_reverse(&code, &mut uses, &mut dead);
        let forwarded = forward_moves(&mut code, &mut uses, &mut dead);
        if !removed && !forwarded { return (code, passes); }
        compact_ops(&mut code, &dead, &mut remap);
    }
}

/// Local destination forwarding, with whole-function use counts and branch barriers.
/// Only dead pure stores disappear; calls/loads retain their errors and effects.
pub(crate) fn optimize(code: Vec<Op>, sites: &[Vec<usize>], regs: usize) -> Vec<Op> {
    optimize_passes(code, sites, regs).0
}

#[cfg(test)]
mod tests {
    use super::{Form, LocalSpecials, NameMap, Op, Value, Vm, lambda_arity, optimize_passes};

    #[test]
    fn eager_and_lazy_lambda_lists_count_bindings_and_preserve_error_order() {
        let parameters = |names: &[&str]| names.iter().map(|name| Form::Sym((*name).into())).collect::<Vec<_>>();
        let mut vm = Vm::new();
        let mut compile = |args: &[Form]| {
            vm.function(args, &[], &NameMap::default(), &LocalSpecials::default(), super::FunctionRequest::default()).map(|(entry, _)| {
                let function = &vm.functions[entry];
                (function.arity, function.required, function.rest)
            })
        };
        let args = parameters(&["a", "a", "&optional", "&other", "&rest", "r"]);
        assert_eq!(lambda_arity(&args), Ok((3, 2, true)));
        assert_eq!(compile(&args), Ok((3, 2, true)));
        // A lazy arity check sees a constant immediately. The eager compiler
        // checks the list structure first, then binds each parameter.
        let bad = parameters(&["nil", "&rest"]);
        assert_eq!(lambda_arity(&bad), Err("cannot bind a constant".into()));
        assert_eq!(compile(&bad), Err("invalid lambda argument list".into()));
    }

    #[test]
    fn dead_move_chain_collapses_in_one_reverse_sweep() {
        let depth = 500;
        let mut code = Vec::with_capacity(depth + 3);
        code.push(Op::Const(0, Value::expect_fixnum(1)));
        for r in 1..=depth {
            code.push(Op::Move(r, r - 1));
        }
        code.push(Op::Const(depth + 1, Value::expect_fixnum(42)));
        code.push(Op::Return(depth + 1));
        let (out, passes) = optimize_passes(code, &[], depth + 2);
        assert!(passes <= 2, "expected <= 2 passes, got {passes}");
        assert_eq!(out.len(), 2);
        assert!(matches!(out[0], Op::Const(r, v) if r == depth + 1 && v == Value::expect_fixnum(42)));
        assert!(matches!(out[1], Op::Return(r) if r == depth + 1));
    }

    #[test]
    fn optimize_preserves_effects_closure_sites_and_jump_barriers() {
        let sites = vec![vec![0]];
        let code = vec![
            Op::Const(0, Value::expect_fixnum(9)),   // 0: captured by closure site[0]
            Op::Global(1, 0),                        // 1: unread, must stay (may void-variable)
            Op::Direct(2, 1, 0, 0),                  // 2: unread, must stay (side effect)
            Op::Closure(3, 0, 0),                    // 3: reads r0 via sites[0]
            Op::Unless(3, 6),                        // 4: jumps to dead op 6 (barrier between 5 and 7)
            Op::Const(4, Value::expect_fixnum(5)),   // 5: live before barrier
            Op::Const(5, Value::expect_fixnum(99)),  // 6: dead, jump target
            Op::Move(6, 4),                          // 7: must NOT forward into 5 across target 6
            Op::Return(6),                           // 8
        ];
        let (out, passes) = optimize_passes(code, &sites, 7);
        assert!(passes <= 2, "expected <= 2 passes, got {passes}");
        assert_eq!(out.len(), 8);
        assert!(matches!(out[0], Op::Const(0, _)));
        assert!(matches!(out[1], Op::Global(1, 0)));
        assert!(matches!(out[2], Op::Direct(2, 1, 0, 0)));
        assert!(matches!(out[3], Op::Closure(3, 0, 0)));
        assert!(matches!(out[4], Op::Unless(3, 6)));
        assert!(matches!(out[5], Op::Const(4, _)));
        assert!(matches!(out[6], Op::Move(6, 4)));
        assert!(matches!(out[7], Op::Return(6)));
    }
}
