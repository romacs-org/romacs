mod common;

use common::*;
use romacs_face::*;

#[test]
fn quoted_reader_is_bounded() {
    assert!(
        matches!(
            Datum::parse(&format!("{}x", "'".repeat(200))),
            Err(DatumError::TooDeep)
        ),
        "quote depth must be bounded"
    );
}
#[test]
fn checked_constructor_refuses_raw_depth_before_cloning() {
    let mut raw = Datum::Nil;
    for _ in 0..40 {
        raw = Datum::List(vec![raw]);
    }
    assert!(
        matches!(BoundedDatum::new(&raw), Err(DatumError::TooDeep)),
        "raw depth must not cross boundary"
    );
}
#[test]
fn shared_atoms_have_an_expanded_byte_budget() {
    let mut h = Heap::default();
    let atom = h.atom(Datum::string(&"x".repeat(1 << 20)));
    let root = h.list(&[atom; 32]);
    assert!(
        Datum::from_graph(&h, root).is_err(),
        "expanded atom bytes must be capped"
    );
}
#[test]
fn printed_bytes_are_bounded() {
    assert!(
        Datum::parse(&format!("\"{}\"", "x".repeat((16 << 20) + 1))).is_err(),
        "printed byte budget must be capped"
    );
}
#[test]
fn absolute_height_scaling_uses_double_precision_then_truncates() {
    let scale = |factor, height| Height::Relative(factor).merge(Some(Height::Absolute(height)));
    assert_eq!(scale(1.5, 105), Height::Absolute(157));
    assert_eq!(scale(-1.5, 105), Height::Absolute(-157));
    assert_eq!(scale(1.0, (1 << 53) + 1), Height::Absolute(1 << 53));
    assert_eq!(scale(2.0, i64::MAX), Height::Absolute(i64::MAX));
    assert_eq!(scale(2.0, i64::MIN), Height::Absolute(i64::MIN));
    assert_eq!(scale(f64::NAN, 105), Height::Absolute(0));
}

#[test]
fn rejected_live_attributes_leave_the_definition_intact() {
    let mut def = FaceDef::default();
    def.set("default", ":height", &d("120")).unwrap();
    def.set("default", ":inherit", &d("(one two)")).unwrap();
    let original = def.clone();
    for (key, bad) in [
        (":height", "1.5"),
        (":inherit", "(one 2)"),
        (":extend", "bad"),
        (":family", "\"\""),
    ] {
        assert!(def.set("default", key, &d(bad)).is_err());
        assert_eq!(def, original, "{key}");
    }
}

#[test]
fn graph_atoms_are_borrowed_until_budget_check() {
    // A reader can return existing atom storage without allocating any copies.
    struct Atom(String);
    impl LispGraph for Atom {
        type Node = ();
        fn view(&self, (): ()) -> NodeView<'_, ()> {
            NodeView::Str(&self.0)
        }
    }
    let atom = Atom("x".repeat(romacs_face::datum::MAX_BYTES + 1));
    assert!(matches!(
        BoundedDatum::from_graph(&atom, ()),
        Err(DatumError::TooManyBytes)
    ));
}
// Subprocess isolation makes an abort a failed parent assertion rather than a
// dead test runner. These are the review's million-deep reproductions.
#[test]
fn million_quotes_do_not_abort() {
    if std::env::var_os("S102_QUOTE_CHILD").is_some() {
        std::thread::Builder::new()
            .stack_size(8 << 20)
            .spawn(|| {
                assert!(matches!(
                    Datum::parse(&format!("{}x", "'".repeat(1_000_000))),
                    Err(DatumError::TooDeep)
                ));
            })
            .unwrap()
            .join()
            .unwrap();
        return;
    }
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "million_quotes_do_not_abort", "--nocapture"])
        .env("S102_QUOTE_CHILD", "1")
        .status()
        .unwrap();
    assert!(
        status.success(),
        "million quotes must return TooDeep without abort: {status}"
    );
}

#[test]
fn million_raw_nodes_do_not_enter_face_apis() {
    if std::env::var_os("S102_RAW_CHILD").is_some() {
        std::thread::Builder::new()
            .stack_size(8 << 20)
            .spawn(|| {
                let mut raw = Datum::Nil;
                for _ in 0..1_000_000 {
                    raw = Datum::List(vec![raw]);
                }
                let result = BoundedDatum::new(&raw);
                assert!(
                    matches!(result, Err(DatumError::TooDeep)),
                    "reject raw before clone"
                );
                // Raw construction is deliberately untrusted; its owner must not
                // recursively drop it. No raw tree enters a face or remap API.
                while let Datum::List(mut items) = raw {
                    raw = items.pop().unwrap();
                }
            })
            .unwrap()
            .join()
            .unwrap();
        return;
    }
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "million_raw_nodes_do_not_enter_face_apis",
            "--nocapture",
        ])
        .env("S102_RAW_CHILD", "1")
        .status()
        .unwrap();
    assert!(
        status.success(),
        "raw million-deep tree must be rejected without cloning: {status}"
    );
}
