//! Legacy kernels, selected once for each cached call site.
//! The evaluator can propagate a quit at kernel entry. Native calls keep
//! the caller's quit scope. The primitive and its argument bounds are the
//! same on both paths (see `registry`).
mod effect;
pub(crate) mod registry;

use crate::{Primitive, Result, Value, Vm, char_table, data::Object, prim, prim_call::Kernel};
use Primitive as Op;
use std::cmp::Ordering;

impl Primitive {
    pub(crate) fn kernel<const ENGINE: bool>(self) -> Kernel {
        match self {
            Op::DeepEqual => equal::<ENGINE>,
            Op::Min => |vm, _, start, n| vm.min_max::<ENGINE>(start, n, Ordering::Less),
            Op::Max => |vm, _, start, n| vm.min_max::<ENGINE>(start, n, Ordering::Greater),
            Op::Append => |vm, _, start, n| vm.append_values::<ENGINE>(start, n),
            Op::Format => format::<ENGINE>,
            Op::Nreverse => nreverse::<ENGINE>,
            Op::EncodeUtf8 => string_as_unibyte::<ENGINE>,
            Op::CopySequence => Vm::copy_sequence::<ENGINE>,
            Op::Add => Vm::add_primitive,
            Op::Sub | Op::Mul | Op::Div | Op::Abs | Op::Less | Op::Equal | Op::Inc | Op::Dec => Vm::numeric_primitive,
            Op::Vector | Op::Aref | Op::Aset => Vm::data_primitive,
            Op::Car | Op::Cdr | Op::Null | Op::Eq | Op::Memq | Op::Assq | Op::Nth | Op::Setcar | Op::Setcdr => Vm::traversal_primitive::<ENGINE>,
            Op::Cons => cons,
            Op::Length => length::<ENGINE>,
            Op::Consp | Op::CarSafe | Op::Symbolp | Op::Integerp | Op::Fixnump => Vm::surface_primitive,
            Op::List | Op::Member | Op::Stringp | Op::Boundp | Op::Defalias | Op::Fset => Vm::bootstrap_primitive::<ENGINE>,
            // Only the image ordinals remain. Each public name resolves to a generated primitive or to Lisp.
            Op::BareSymbol | Op::Nconc | Op::Message | Op::ExpandFileName | Op::FileDirectoryP
            | Op::LookupKey | Op::InsertInherit | Op::Widen | Op::HashTableKeys | Op::HashTableValues
            | Op::HashTableContainsP | Op::HashNext | Op::HashKeyAt | Op::HashValueAt | Op::CustomVariableP
            | Op::KillNew | Op::CurrentKill | Op::YankPart | Op::YankFinalize | Op::YankPropertyRun
            | Op::WindowChild | Op::FramePixelWidth | Op::FramePixelHeight | Op::RemoveOverlays
            | Op::Bignump | Op::Eval | Op::Provide | Op::MakeObsolete | Op::MakeObsoleteVariable
            | Op::SetAdvertisedCallingConvention => |_, p, _, _| Err(format!("retired primitive {}", p.name())),
            Op::ClosureMetadata | Op::ClosureDocument | Op::MakeInterpretedClosure => Vm::interpreted_closure_primitive,
            Op::SymbolValue | Op::SpecialVariableP | Op::MakeVariableBufferLocal
            | Op::DefvarBoundp | Op::DefvarSetDefault | Op::DefvarFileLocal | Op::Fboundp | Op::Set
            | Op::Makunbound | Op::MakeLocalVariable => Vm::variable_primitive,
            Op::Featurep => feature,
            Op::CacheStats | Op::CacheClear | Op::CacheEntries => |vm, p, _, n| vm.cache_primitive(p, n),
            Op::ProcessLines => |vm, _, start, n| vm.process_lines(start, n),
            Op::Apply | Op::Throw | Op::Signal => |_, _, _, _| Err("primitive requires executor adapter".into()),
            Op::Load | Op::Require | Op::Macroexpand | Op::AutoloadDoLoad | Op::ReadHostEvent
            | Op::FormatModeLine | Op::EvalToplevel => borrowed,
            p if crate::hash::is_hash_primitive(p) => Vm::hash_primitive_result,
            p if crate::regexp::is_regexp_primitive(p) => Vm::regexp_primitive_result,
            p => editor_kernel(p),
        }
    }
}

fn editor_kernel(p: Op) -> Kernel {
    match p {
        Op::TempBuffer | Op::GetBuffer | Op::SwitchToBuffer | Op::EmacsLispMode | Op::MenuBarMode
        | Op::ForceModeLineUpdate | Op::LocateLibrary | Op::Daemonp | Op::DaemonInitialized => Vm::eval_buffer_primitive,
        Op::DefineKey | Op::MakeSparseKeymap | Op::Keymapp | Op::GlobalSetKey
        | Op::CurrentGlobalMap | Op::UseLocalMap | Op::Kbd => Vm::keymap_primitive,
        Op::Get | Op::Put | Op::RawPropertiesAt | Op::GetCharProperty | Op::BufferSubstring
        | Op::YankFontLockFace | Op::YankCategory | Op::GetProperty
        | Op::MakeMarker | Op::SetMarker | Op::CopyMarker | Op::MarkerPosition | Op::MarkerBuffer
        | Op::MarkerInsertionType | Op::SetMarkerInsertionType | Op::InsertBeforeMarkers
        | Op::MakeOverlay | Op::MoveOverlay | Op::DeleteOverlay | Op::OverlayStart | Op::OverlayEnd
        | Op::OverlayGet | Op::OverlayPut | Op::OverlaysAt | Op::OverlaysIn | Op::NextOverlayChange => Vm::annotation_primitive,
        Op::Insert | Op::DeleteRegion | Op::Substring | Op::Narrow | Op::CharToByte
        | Op::ByteToChar | Op::SetMultibyte | Op::BufferString | Op::ByteString | Op::DecodeUtf8
        | Op::StringToBytes | Op::IsMultibyte | Op::InsertFileBytes | Op::EncodeBufferUtf8
        | Op::DecodeBufferUtf8 => Vm::buffer_primitive,
        Op::DefineError | Op::ErrorMessage => |_, _, _, _| Err("wrong primitive arity".into()),
        Op::DisplayDefineFace | Op::SelectedFrame | Op::WindowVscroll
        | Op::SetWindowVscroll | Op::DisplayError => Vm::display_primitive,
        Op::SelectedWindow | Op::WindowBuffer | Op::WindowStart | Op::WindowPoint | Op::DeleteWindowInternal
        | Op::FrameSelectedWindow | Op::MinibufferWindow | Op::SetWindowMargins | Op::SetWindowParameter
        | Op::SetWindowPoint | Op::SetWindowStart | Op::WindowTotalHeight | Op::SplitWindowInternal
        | Op::WindowResizeApply | Op::SetWindowNewPixel | Op::WindowNewPixel | Op::WindowParent
        | Op::WindowNextSibling | Op::WindowPrevSibling | Op::FrameRootWindow
        | Op::Windowp | Op::WindowLiveP | Op::WindowParameter | Op::WindowParameters | Op::WindowMargins
        | Op::WindowPixelWidth | Op::WindowPixelHeight | Op::WindowTotalWidth => Vm::window_primitive,
        _ => unreachable!("not an editor primitive: {p:?}"),
    }
}

impl Vm {
    pub(crate) fn primitive(&mut self, p: Op, start: usize, n: usize) -> Result<Value> {
        p.kernel::<false>()(self, p, start, n)
    }
}

fn borrowed(_: &mut Vm, _: Op, _: usize, _: usize) -> Result<Value> {
    Err("a loader primitive is lent from its engine (`loader_body`), never called here".into())
}

fn equal<const ENGINE: bool>(vm: &mut Vm, _: Op, start: usize, n: usize) -> Result<Value> {
    if ENGINE {
        vm.inside_quit_scope(|vm| vm.equal_call(start, n))
    } else {
        vm.equal_call(start, n)
    }
}

fn format<const ENGINE: bool>(vm: &mut Vm, _: Op, start: usize, n: usize) -> Result<Value> {
    if ENGINE {
        vm.inside_quit_scope(|vm| vm.format_polled(start, n))
    } else {
        vm.format_polled(start, n)
    }
}

fn nreverse<const ENGINE: bool>(vm: &mut Vm, _: Op, start: usize, n: usize) -> Result<Value> {
    if n != 1 { return Err("wrong primitive arity".into()); }
    vm.core_nreverse::<ENGINE>(vm.mutator.stack[start])
}

fn string_as_unibyte<const ENGINE: bool>(vm: &mut Vm, _: Op, start: usize, n: usize) -> Result<Value> {
    if n != 1 { return Err("wrong primitive arity".into()); }
    vm.string_as_unibyte::<ENGINE>(vm.mutator.stack[start])
}

fn feature(vm: &mut Vm, _: Op, start: usize, n: usize) -> Result<Value> {
    match vm.mutator.stack[start..start + n] {
        [feature] => vm.feature_primitive(&[feature]),
        [feature, subfeature] => vm.feature_primitive(&[feature, subfeature]),
        _ => Err("wrong primitive arity".into()),
    }
}

fn cons(vm: &mut Vm, _: Op, start: usize, n: usize) -> Result<Value> {
    if n != 2 { return Err("wrong primitive arity".into()); }
    Ok(vm.alloc_cons(vm.mutator.stack[start], vm.mutator.stack[start + 1]))
}

fn list_length_polled<const ENGINE: bool>(vm: &mut Vm, list: Value) -> Result<usize> {
    let mut tail = list;
    let mut walk = crate::tails::TailWalk::new(list);
    let mut count = 0usize;
    while let Some((_, next)) = vm.cons_pair_if(tail) {
        count += 1;
        tail = next;
        let steps = walk.checked_step(tail).map_err(|_| "circular list")?;
        if crate::tails::tail_poll_due(steps) {
            vm.kernel_poll::<ENGINE>()?;
        }
    }
    if tail == Value::NIL { Ok(count) } else { Err("list required".into()) }
}

fn length<const ENGINE: bool>(vm: &mut Vm, _: Op, start: usize, n: usize) -> Result<Value> {
    if n != 1 { return Err("wrong primitive arity".into()); }
    let value = vm.mutator.stack[start];
    let len = if value.tag_is(3) {
        list_length_polled::<ENGINE>(vm, value)?
    } else {
        vm.non_cons_length(value).map_err(|fault| match fault {
            prim::Fault::Error(msg) => msg,
            _ => "sequence required".into(),
        })?
    };
    Value::integer(len)
}

impl Vm {
    /// Length of any non-cons value accepted by GNU `Flength`: nil, strings,
    /// vectors, records, bool-vectors, char-tables (including syntax tables),
    /// and closures. Preserves errors from `closure_length`.
    pub(crate) fn non_cons_length(&mut self, value: Value) -> std::result::Result<usize, prim::Fault> {
        if value == Value::NIL {
            return Ok(0);
        }
        match value.tag() {
            4 => self.closure_length(value).map_err(prim::Fault::Error),
            0 => match self.object_if(value) {
                Some(Object::String(s) | Object::RawString(s)) => Ok(s.len()),
                Some(Object::Vector(v) | Object::Record(v)) => Ok(v.len()),
                Some(Object::BoolVector(v)) => Ok(v.len),
                Some(Object::CharTable(_)) => Ok(char_table::CharTable::LEN),
                Some(Object::Bytes(v)) => Ok(v.len()),
                _ => Err(prim::Fault::Wrong("sequencep", value)),
            },
            _ => Err(prim::Fault::Wrong("sequencep", value)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Op, Value, Vm};
    use crate::quit::QuitSignal;
    use std::sync::Arc;

    #[test]
    fn length_polls_in_engine_scope_and_completes_outside_quit_scope() {
        let mut vm = Vm::new();
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let list = vm.eval_source_raw("(make-list 10000 'a)").unwrap();
        let call = |vm: &mut Vm, engine: bool| {
            vm.mutator.stack.enter_kernel(&[list]);
            let res = if engine {
                Op::Length.kernel::<true>()(vm, Op::Length, 0, 1)
            } else {
                vm.primitive(Op::Length, 0, 1)
            };
            vm.mutator.stack.leave_kernel();
            res
        };
        assert!(signal.interrupt());
        assert_eq!(vm.outside_quit_scope(|vm| call(vm, false)), Ok(Value::expect_fixnum(10000)));
        assert!(signal.due());
        assert!(vm.take_escape().is_none());
        assert_eq!(call(&mut vm, true).err().as_deref(), Some(crate::quit::ESCAPED));
        assert!(!signal.due());
        assert!(vm.take_escape().is_some());
    }
}
