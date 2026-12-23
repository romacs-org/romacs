//! Recover a legacy primitive's typed fault from its diagnostic while
//! the original arguments are still in their registers. No Lisp allocation.
use crate::{Primitive, Value, Vm, data::Object, prim::Fault};

/// `CHECK_CHARACTER_CDR` (keymap.c:1158) names the end of the first character range.
pub(super) fn key_range_end(vm: &Vm, sequence: Value) -> Option<Value> {
    let Some(Object::Vector(events)) = vm.object_if(sequence) else { return None };
    events.iter().find_map(|&event| {
        let (from, end) = vm.cons_pair(event).ok()?;
        from.integer_value().map(|_| end)
    })
}

/// The specific diagnostics take precedence over substring matches.
pub(super) fn classify(
    vm: &Vm, p: Primitive, start: usize, argc: usize, [x, y]: [Value; 2], error: &str,
) -> Option<Fault> {
    use Primitive as Op;
    Some(match (p, error) {
        (_, "Marker does not point anywhere" | "Stack overflow in equal"
            | "Attempt to store non-byte value into unibyte string") => Fault::Error(error.into()),
        (_, text) if text.starts_with("Cannot convert character at index") => Fault::Error(error.into()),
        (Op::Provide, "provide subfeatures list required") => Fault::Wrong("listp", y),
        (_, text) if text.starts_with("not-unicode-string") => Fault::NotUnicode(x),
        (Op::Fset, "fset cyclic function indirection")
        | (Op::Defalias, "defalias cyclic function indirection") => Fault::CyclicFunctionIndirection(x),
        (Op::Fset, "fset setting constant")
        | (Op::Set | Op::Makunbound | Op::MakeLocalVariable | Op::MakeVariableBufferLocal, "setting constant") => Fault::SettingConstant(x),
        // GNU refuses nil a definition. No rule is named for the calls it
        // accepts and Romacs refuses, whose name is a symbol all the same.
        (Op::Defalias, text) if matches!(x, Value::NIL | Value::TRUE) && is_type_error(text) => {
            return (x == Value::NIL && y != Value::NIL).then_some(Fault::SettingConstant(x));
        }
        (Op::Fset, "fset symbol required") => Fault::Wrong("symbolp", x),
        (Op::SymbolValue, "unbound variable") => Fault::VoidVariable(x),
        (Op::Aset, "character required") => Fault::Wrong("characterp", vm.mutator.stack[start + 2]),
        (Op::Aref | Op::Aset, text) if is_type_error(text) || text.contains("index out of range") => array_access(vm, x, y, text),
        (_, text) if text.contains("index out of range") => match p {
            // validate_interval_range uses the position as both ends.
            Op::GetProperty | Op::RawPropertiesAt => Fault::Range(x, x),
            // get_char_property_and_overlay signals with the position alone.
            Op::GetCharProperty => Fault::Range1(x),
            _ => Fault::Range(x, y),
        },
        (_, text) if is_type_error(text) => {
            let (predicate, value) = first_argument(p).map(|predicate| (predicate, x))
                .or_else(|| editor_argument(vm, p, &vm.mutator.stack[start..start + argc]))
                .or_else(|| required_argument(vm, p, start, argc, [x, y]))?;
            Fault::Wrong(predicate, value)
        }
        _ => return None,
    })
}

fn is_type_error(error: &str) -> bool {
    error.contains("required") || error.contains("value type")
}

/// data.c Faref and Faset: the index is a fixnum, then the array an array,
/// then the index in range. A closure is one, less the slots it cannot show.
fn array_access(vm: &Vm, array: Value, index: Value, error: &str) -> Fault {
    let is_array = array.tag_is(4) || matches!(vm.object_if(array), Some(
        Object::Vector(_) | Object::Record(_) | Object::BoolVector(_) | Object::CharTable(_)
        | Object::String(_) | Object::RawString(_) | Object::Bytes(_)));
    if index.integer_value().is_none() {
        Fault::Wrong("fixnump", index)
    } else if error == "character index required" {
        Fault::Wrong("characterp", index)
    } else if !is_array || is_type_error(error) {
        Fault::Wrong("arrayp", array)
    } else {
        Fault::Range(array, index)
    }
}

/// What the first argument must be, of a primitive whose type errors all
/// blame it.
fn first_argument(p: Primitive) -> Option<&'static str> {
    use Primitive as Op;
    Some(match p {
        Op::Load | Op::Format | Op::Message | Op::GetBuffer | Op::SwitchToBuffer | Op::EncodeUtf8 | Op::DecodeUtf8 | Op::StringToBytes => "stringp",
        Op::Require | Op::Provide | Op::Featurep | Op::SymbolValue | Op::Boundp | Op::Fboundp | Op::Set | Op::Makunbound
        | Op::MakeLocalVariable | Op::MakeVariableBufferLocal | Op::SpecialVariableP | Op::Defalias => "symbolp",
        Op::Setcar | Op::Setcdr => "consp",
        Op::Car | Op::Cdr | Op::KillNew | Op::Macroexpand | Op::Kbd => "listp",
        Op::Length | Op::Nreverse | Op::CopySequence => "sequencep",
        Op::ByteToChar => "fixnump",
        Op::CharToByte | Op::OverlaysAt | Op::NextOverlayChange | Op::CopyMarker => "integer-or-marker-p",
        Op::MarkerPosition | Op::MarkerBuffer | Op::MarkerInsertionType | Op::SetMarkerInsertionType => "markerp",
        Op::OverlayStart | Op::OverlayEnd | Op::OverlayGet | Op::OverlayPut | Op::DeleteOverlay => "overlayp",
        Op::WindowBuffer | Op::WindowParameter | Op::SetWindowParameter | Op::DeleteWindowInternal => "windowp",
        Op::WindowStart | Op::WindowPoint | Op::WindowVscroll | Op::SetWindowVscroll | Op::WindowMargins => "window-live-p",
        Op::WindowTotalHeight | Op::WindowTotalWidth | Op::WindowPixelHeight | Op::WindowPixelWidth | Op::WindowNewPixel
        | Op::WindowParent | Op::WindowChild | Op::WindowNextSibling | Op::WindowPrevSibling | Op::WindowParameters => "window-valid-p",
        _ => return None,
    })
}

/// The predicate and argument GNU checks first of those ARGS fail, for a
/// buffer, text, window or keymap primitive that checks several.
fn editor_argument(vm: &Vm, p: Primitive, args: &[Value]) -> Option<(&'static str, Value)> {
    use Primitive as Op;
    let arg = |i: usize| args.get(i).copied().unwrap_or(Value::NIL);
    let bad = |i: usize, predicate, ok: &dyn Fn(Value) -> bool| (!ok(arg(i))).then(|| (predicate, arg(i)));
    let position = |i| bad(i, "integer-or-marker-p", &|v| vm.scalar_position(v).is_ok());
    let integer = |i, predicate| bad(i, predicate, &|v| v.integer_value().is_some());
    let margin = |i| if arg(i) == Value::NIL { None } else { integer(i, "integerp") };
    let is_buffer = |v: Value| v == Value::NIL || matches!(vm.object_if(v), Some(Object::Buffer(_) | Object::ByteBuffer(_)));
    let buffer = |i| bad(i, "bufferp", &is_buffer);
    let text = |i| bad(i, "buffer-or-string-p", &|v| is_buffer(v) || vm.str_view(v).is_some());
    let window = |predicate| bad(0, predicate, &|v| v == Value::NIL
        || vm.window(v).is_ok_and(|w| if predicate == "window-live-p" { w.live() } else { !w.dead() }));
    match p {
        Op::Substring | Op::BufferSubstring | Op::OverlaysIn => position(0).or_else(|| position(1)),
        Op::ByteString => (0..args.len()).find_map(|i| integer(i, "integerp")),
        Op::GetProperty => text(2).or_else(|| position(0)),
        Op::RawPropertiesAt => text(1).or_else(|| position(0)),
        Op::GetCharProperty => position(0).or_else(|| text(2)),
        Op::SetMarker => buffer(2).or_else(|| bad(0, "markerp", &|v| vm.marker(v).is_ok())).or_else(|| position(1)),
        Op::MakeOverlay => buffer(2).or_else(|| position(0)).or_else(|| position(1)),
        Op::MoveOverlay => bad(0, "overlayp", &|v| vm.overlay(v).is_ok()).or_else(|| buffer(3)).or_else(|| position(1)).or_else(|| position(2)),
        Op::SetWindowStart => window("window-live-p").or_else(|| position(1)),
        Op::SetWindowMargins => window("window-live-p").or_else(|| margin(1)).or_else(|| margin(2)),
        Op::SetWindowNewPixel => window("window-valid-p").or_else(|| integer(1, "integerp")),
        Op::SplitWindowInternal => window("window-valid-p").or_else(|| integer(1, "fixnump")),
        Op::DefineKey => bad(0, "keymapp", &|v| vm.resolve_keymap(v).is_some())
            .or_else(|| bad(1, "arrayp", &|v| vm.str_view(v).is_some() || matches!(vm.object_if(v), Some(Object::Vector(_))))),
        _ => None,
    }
}

/// The predicate and argument a list, number or closure primitive blames;
/// None for one no rule here names, whose signal then has no data.
fn required_argument(
    vm: &Vm, p: Primitive, start: usize, argc: usize, [x, y]: [Value; 2],
) -> Option<(&'static str, Value)> {
    use Primitive as Op;
    Some(match p {
        Op::Memq | Op::Assq | Op::Member => ("listp", y),
        Op::Nth if vm.bigint_value(x).is_none() => ("integerp", x),
        Op::Nth => ("listp", nth_list_error_argument(vm, x, y)),
        Op::MakeInterpretedClosure if !y.tag_is(3) => ("consp", y),
        // Then its arguments, its interactive form and that form's cdr. The
        // rest of what Romacs refuses GNU accepts, and none is blamed.
        Op::MakeInterpretedClosure => {
            let form = if argc > 4 { vm.mutator.stack[start + 4] } else { Value::NIL };
            let rest = vm.cons_pair_if(form).map_or(Value::NIL, |(_, rest)| rest);
            ("listp", [x, form, rest].into_iter().find(|&v| v != Value::NIL && !v.tag_is(3))?)
        }
        Op::Add | Op::Sub | Op::Mul | Op::Div | Op::Abs | Op::Less | Op::Equal | Op::Inc | Op::Dec | Op::Min | Op::Max => {
            let markers = p != Op::Abs;
            let value = vm.mutator.stack[start..start + argc]
                .iter()
                .copied()
                .find(|&v| vm.coerce_number(v, markers).is_err())
                .unwrap_or(x);
            (if markers { "number-or-marker-p" } else { "numberp" }, value)
        }
        _ => return None,
    })
}

/// On an nthcdr error, blame the original list; when the final car
/// fails, blame the atom reached. Only the error path repeats the walk.
fn nth_list_error_argument(vm: &Vm, index: Value, list: Value) -> Value {
    let count = index.integer_value().and_then(|n| usize::try_from(n.max(0)).ok()).unwrap_or(usize::MAX);
    let mut tail = list;
    for _ in 0..count {
        let Ok((_, next)) = vm.cons_pair(tail) else { return list };
        tail = next;
    }
    tail
}
