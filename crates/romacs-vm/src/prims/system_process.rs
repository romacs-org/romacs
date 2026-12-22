//! GNU process.c list-system-processes and process-attributes. The host
//! reads each system's process table as native data (`host/proc_table.rs`),
//! as sysdep.c's branches do; the Lisp values are made here, for both alike.
use super::{Fault, Integer, Kind, Leaf, Out, Step, Value};
use crate::{host::Attribute, numbers::bignum_ops::IntResult};

defsubr! { name = "list-system-processes", gnu = "process.c:8524", effect = Global,
fn list_system_processes(cx) -> Next {
    let directory = cx.variable_or_nil("default-directory")?;
    if let Some(call) = super::fileio::handler(cx, directory, "list-system-processes", vec![])? { return call; }
    let mut pids = match crate::host::process_ids() {
        Ok(pids) => pids,
        // sysdep.c's Darwin branch answers nil without a process table.
        Err(_) if cfg!(target_os = "macos") => Vec::new(),
        Err(error) => {
            let proc = cx.string("/proc");
            let data = cx.cons(proc, Value::NIL);
            return Err(cx.file_errno_data("Opening directory", &error, data));
        }
    };
    // GNU lists /proc as read, and the Darwin kernel's records last first.
    if cfg!(target_os = "linux") { pids.reverse(); }
    let mut list = Value::NIL;
    for pid in pids { list = cx.cons(Value::expect_fixnum(pid), list); }
    Ok(Step::Done(list))
}}

defsubr! { name = "process-attributes", gnu = "process.c:8542", effect = Global,
fn process_attributes(cx, pid: Value) -> Next {
    let directory = cx.variable_or_nil("default-directory")?;
    if let Some(call) = super::fileio::handler(cx, directory, "process-attributes", vec![pid])? { return call; }
    let pid = process_id(cx, pid)?;
    let Some(attrs) = crate::host::process_attributes(pid, super::time_value::now_nanos) else { return Ok(Step::Done(Value::NIL)) };
    Ok(Step::Done(attribute_list(cx, attrs)?))
}}

fn pid_range_error() -> Fault {
    Fault::Error("Not an in-range integer, integral float, or cons of integers".into())
}

/// Both process.c callers check `NUMBERP` before `CONS_TO_INTEGER`. Never
/// narrow a larger value to another process ID or round toward PID zero.
pub(super) fn process_id(cx: &Leaf<'_>, pid: Value) -> Result<i32, Fault> {
    match cx.kind(pid) {
        Kind::Integer => pid.integer_value().and_then(|n| i32::try_from(n).ok()).ok_or_else(pid_range_error),
        Kind::Float => {
            let n = cx.float_value(pid)?;
            let magnitude = crate::numbers::exact_unsigned(n.abs()).ok_or_else(pid_range_error)?;
            let signed = if n < 0.0 { -i128::from(magnitude) } else { i128::from(magnitude) };
            i32::try_from(signed).map_err(|_| pid_range_error())
        }
        Kind::Bignum => Err(pid_range_error()),
        _ => Err(Fault::Wrong("numberp", pid)),
    }
}

/// A missing process name can be a decimal PID. Check the entire name
/// even if its numeric prefix already overflows.
pub(super) fn decimal_pid(name: &str) -> Result<Option<i32>, Fault> {
    let digits = name.strip_prefix(['+', '-']).unwrap_or(name);
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) { return Ok(None); }
    name.parse().map(Some).map_err(|_| pid_range_error())
}

/// process.c's `check_integer_range` for a signal supplied as a fixnum.
pub(super) fn signal_code(Integer(n): Integer) -> Result<i32, Fault> {
    i32::try_from(n).map_err(|_| {
        Fault::Range3(Value::expect_fixnum(n), Value::expect_fixnum(i32::MIN), Value::expect_fixnum(i32::MAX))
    })
}

pub(super) fn signal_number(cx: &Leaf<'_>, code: Value) -> Result<i32, Fault> {
    if let Some(n) = code.integer_value() { return signal_code(Integer(n)); }
    if cx.kind(code) != Kind::Symbol { return Err(Fault::Wrong("symbolp", code)); }
    let name = cx.symbol_name_ref(code)?;
    crate::subprocess::signal_number(name).ok_or_else(|| Fault::Error(format!("Undefined signal name {name}")))
}

/// `code_convert_string_norecord` (BYTES, `Vlocale_coding_system`, 0): decoded
/// without recording the coding system; as given when there is none.
fn locale_decoded(cx: &mut Leaf<'_>, bytes: Vec<u8>) -> Out {
    let coding = cx.variable_or_nil("locale-coding-system")?;
    if coding == Value::NIL { return Ok(cx.make_string(bytes, false)); }
    let last = cx.intern("last-coding-system-used");
    let saved = cx.variable_value(last)?.unwrap_or(Value::NIL);
    let text = cx.decode_output(&bytes, coding);
    cx.store_variable(last, saved)?;
    text
}

/// ATTRS as GNU's alist, which it conses in their order: the last is first.
fn attribute_list(cx: &mut Leaf<'_>, attrs: Vec<(&str, Attribute)>) -> Out {
    let mut list = Value::NIL;
    for (key, value) in attrs {
        let value = attribute_value(cx, value)?;
        let key = cx.intern(key);
        let pair = cx.cons(key, value);
        list = cx.cons(pair, list);
    }
    Ok(list)
}

fn attribute_value(cx: &mut Leaf<'_>, value: Attribute) -> Out {
    match value {
        Attribute::Integer(n) => Ok(cx.int_result(IntResult::from_i128(n))),
        Attribute::Float(n) => Ok(cx.float(n)),
        Attribute::Time { ticks, hz } => super::time::ticks_time(cx, ticks, hz),
        Attribute::Text(bytes) => {
            let multibyte = !bytes.is_ascii() && std::str::from_utf8(&bytes).is_ok();
            Ok(cx.make_string(bytes, multibyte))
        }
        Attribute::Locale(bytes) => locale_decoded(cx, bytes),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn process_ids_and_signal_numbers_must_fit_the_host() {
        let mut vm = crate::Vm::new();
        let mut cx = Leaf::new(&mut vm);
        for n in [i32::MIN, -1, 0, 1, 2, 3, 9, 18, 20, i32::MAX] {
            let code = Value::expect_fixnum(n);
            let float = cx.float(f64::from(n));
            assert_eq!(process_id(&cx, code).ok(), Some(n));
            assert_eq!(process_id(&cx, float).ok(), Some(n));
            assert!(matches!(decimal_pid(&n.to_string()), Ok(Some(id)) if id == n));
            assert_eq!(signal_number(&cx, code).ok(), Some(n));
        }
        for n in [-2_147_483_649, 2_147_483_648, 4_294_967_296, 4_294_967_297, 4_294_967_305_i64] {
            let code = Value::expect_fixnum(n);
            assert!(matches!(process_id(&cx, code), Err(Fault::Error(_))));
            assert!(matches!(decimal_pid(&n.to_string()), Err(Fault::Error(_))));
            assert!(matches!(signal_number(&cx, code), Err(Fault::Range3(value, min, max))
                if value == code && min == Value::expect_fixnum(i32::MIN)
                                 && max == Value::expect_fixnum(i32::MAX)));
        }
        for n in [-2_147_483_649.0, 2_147_483_648.0, -3.2, 0.5, f64::NAN, f64::INFINITY] {
            let float = cx.float(n);
            assert!(matches!(process_id(&cx, float), Err(Fault::Error(_))));
        }
        let huge = cx.bigint(u128::MAX.into());
        assert!(matches!(process_id(&cx, huge), Err(Fault::Error(_))));
        assert!(matches!(signal_number(&cx, huge), Err(Fault::Wrong("symbolp", _))));
        assert!(matches!(decimal_pid("4294967296x"), Ok(None)));
    }

    #[test]
    fn native_attributes_become_gnus_alist() {
        let mut vm = crate::Vm::new();
        let mut cx = Leaf::new(&mut vm);
        let undecided = cx.intern("undecided");
        assert!(cx.store_variable_named("locale-coding-system", undecided).is_ok());
        let attrs = vec![
            ("vsize", Attribute::Integer(1 << 61)),
            ("tpgid", Attribute::Integer(-1)),
            ("pcpu", Attribute::Float(1.5)),
            ("start", Attribute::Time { ticks: 1_700_000_000_000_000_001, hz: 1_000_000_000 }),
            ("state", Attribute::Text(b"R".to_vec())),
            ("user", Attribute::Text("ü".into())),
            ("args", Attribute::Locale(b"x y".to_vec())),
        ];
        let Ok(list) = attribute_list(&mut cx, attrs) else { panic!("an attribute was refused") };
        assert!(cx.store_variable_named("attrs", list).is_ok());
        // Text the locale decodes is multibyte, and leaves no trace of the decoding.
        let got = vm.eval_source("(list attrs (multibyte-string-p (cdr (car attrs))) (multibyte-string-p (cdr (car (cdr (cdr attrs))))) last-coding-system-used)")
            .and_then(crate::Local::display);
        assert_eq!(got.as_deref(), Ok(concat!(
            r#"(((args . "x y") (user . "ü") (state . "R") (start 1700000000000000001 . 1000000000)"#,
            " (pcpu . 1.5) (tpgid . -1) (vsize . 2305843009213693952)) t nil nil)")));
    }
}

// fns.c:3688: getloadavg's averages, times 100 and truncated unless
// USE-FLOATS.
defsubr! { name = "load-average", gnu = "fns.c:3688", effect = Reads,
fn load_average(cx; optional use_floats: Value) {
    let loads = crate::host::load_average()
        .ok_or_else(|| Fault::Error("load-average not implemented for this operating system".into()))?;
    let mut list = Value::NIL;
    for load in loads.into_iter().rev() {
        let value = if use_floats == Value::NIL {
            // sysinfo gives a nonnegative fixed-point load with 16 fraction bits.
            let hundredths = crate::numbers::exact_unsigned((100.0 * load).trunc())
                .ok_or_else(|| Fault::Error("Invalid system load".into()))?;
            Value::expect_fixnum(hundredths)
        } else { cx.float(load) };
        list = cx.cons(value, list);
    }
    Ok(list)
}}
